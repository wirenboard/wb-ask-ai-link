#!/usr/bin/env python3
"""
Заглушка шлюза Ask AI: сервер с API как у OpenAI (vLLM).

Держит поток комментариями SSE, отдаёт ответ одним куском с подписью ИИ, шлёт
события хода в связь, принимает остановку, узнаёт повтор и второй ход по посту,
применяет список ников. Адрес модели: http://<host>:<port>/v1/chat/completions
"""

import argparse
import json
import re
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

TRUSTED_HEADER_PREFIX = "x-ask-ai-"
MODEL_NAME = "ask-ai-stub"
FOOTER_WRAP = "wb-ask-ai-link-footer"
FOOTER_BLOCK = re.compile(r"\n*\[wrap=" + FOOTER_WRAP + r"\].*?\[/wrap\]", re.DOTALL)
STOP_PATH = re.compile(r"^/v1/requests/([^/]+)/stop$")
HISTORY_START = "Here is the conversation so far:\n"
LATEST_START = "Latest post is by "
# Discourse AI joins topic posts as "ник: (время) текст"; the time marks the start of a post.
TIME = r"\((?:just now|\d+ (?:minute|hour|day|week|month|year)s? ago)\) "
POST_START = re.compile(r"^([\w.\-]+): " + TIME, re.MULTILINE)
# The first post of the history comes without its time.
FIRST_POST_START = re.compile(r"([\w.\-]+): (?:" + TIME + r")?")
STEP_TEXTS = [
    "Читаю вопрос и историю темы",
    "Ищу в документации Wiren Board",
    "Собираю ответ",
]
CLOSING_EVENTS = {"rejected", "finished", "stopped", "failed"}


def log(message):
    """
    Пишет строку журнала с меткой времени в stdout.
    """
    stamp = datetime.now(timezone.utc).strftime("%H:%M:%S")
    print(f"[{stamp}] {message}", flush=True)


def now_iso():
    """
    Возвращает текущее время UTC в ISO 8601.
    """
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def trusted_ids(headers):
    """
    Возвращает заголовки X-Ask-Ai-* словарём: имя без префикса в нижнем регистре.
    """
    found = {}
    for name, value in headers.items():
        if name.lower().startswith(TRUSTED_HEADER_PREFIX):
            found[name.lower()[len(TRUSTED_HEADER_PREFIX):]] = value
    return found


def message_text(message):
    """
    Возвращает текст сообщения: строку или склейку текстовых частей.
    """
    content = message.get("content")
    if isinstance(content, list):
        content = "".join(part.get("text", "") for part in content if isinstance(part, dict))
    return str(content or "")


def last_user_text(messages):
    """
    Возвращает текст последнего сообщения пользователя или пустую строку.
    """
    for message in reversed(messages):
        if message.get("role") == "user":
            return message_text(message)
    return ""


def filter_history(text, allowed_usernames):
    """
    Возвращает (посты истории, допущенные к модели, отброшенные ники, вырезано подписей).
    """
    footers = len(FOOTER_BLOCK.findall(text))
    text = FOOTER_BLOCK.sub("", text)
    start = text.find(HISTORY_START)
    if start < 0:
        return [], [], footers
    history = text[start + len(HISTORY_START):]
    latest = history.find(LATEST_START)
    if latest >= 0:
        history = history[:latest]

    kept, dropped = [], []
    first = FIRST_POST_START.match(history)
    matches = ([first] if first else []) + list(POST_START.finditer(history, first.end() if first else 0))
    for index, match in enumerate(matches):
        end = matches[index + 1].start() if index + 1 < len(matches) else len(history)
        username = match.group(1)
        if username in allowed_usernames:
            kept.append(history[match.start():end].strip())
        else:
            dropped.append(username)
    return kept, dropped, footers


class Turn:
    """
    Ход шлюза: один request_id, ответ и признаки остановки и завершения.
    """

    def __init__(self, request_id, post_id):
        self.request_id = request_id
        self.post_id = post_id
        self.state = "running"
        self.answer = ""
        self.started = time.monotonic()
        self.stop_requested = threading.Event()
        self.done = threading.Event()


class Gateway:
    """
    Общее состояние заглушки: ходы, держатели постов, ранние остановки, отправка событий.
    """

    def __init__(self, options):
        self.options = options
        self.lock = threading.Lock()
        self.turns = {}
        self.post_holders = {}
        self.early_stops = {}

    def prune(self):
        """
        Забывает ходы и ранние остановки старше срока хода связи.
        """
        limit = time.monotonic() - self.options.ttl
        for request_id, turn in list(self.turns.items()):
            if turn.done.is_set() and turn.started < limit:
                del self.turns[request_id]
                if self.post_holders.get(turn.post_id) == request_id:
                    del self.post_holders[turn.post_id]
        for request_id, stopped_at in list(self.early_stops.items()):
            if stopped_at < limit:
                del self.early_stops[request_id]

    def claim(self, request_id, post_id):
        """
        Решает, что делать с запросом хода: возвращает (роль, ход).
        """
        with self.lock:
            self.prune()
            existing = self.turns.get(request_id)
            if existing:
                return "repeat", existing
            if self.early_stops.pop(request_id, None):
                turn = Turn(request_id, post_id)
                turn.state = "stopped"
                turn.done.set()
                self.turns[request_id] = turn
                return "early_stop", turn
            holder = self.turns.get(self.post_holders.get(post_id))
            if holder and holder.state in ("running", "answered"):
                return "duplicate", Turn(request_id, post_id)
            running = sum(1 for turn in self.turns.values() if turn.state == "running")
            if running >= self.options.max_turns:
                return "busy", Turn(request_id, post_id)
            turn = Turn(request_id, post_id)
            self.turns[request_id] = turn
            self.post_holders[post_id] = request_id
            return "new", turn

    def stop(self, request_id):
        """
        Останавливает идущий ход или запоминает остановку хода, которого ещё нет.
        """
        with self.lock:
            turn = self.turns.get(request_id)
            if turn is None:
                self.early_stops[request_id] = time.monotonic()
                return "early"
            if turn.state == "running":
                turn.stop_requested.set()
                return "stopping"
            return turn.state

    def send_event(self, request_id, event, **fields):
        """
        Шлёт событие хода в связь; закрывающие события повторяет на сбоях.
        """
        key = self.api_key()
        if not key:
            log(f"    событие {event} не отправлено: нет ключа API в {self.options.api_key_file}")
            return
        body = json.dumps({"request_id": request_id, "event": event, "ts": now_iso(), **fields})
        attempts = 3 if event in CLOSING_EVENTS else 1
        for attempt in range(1, attempts + 1):
            request = urllib.request.Request(
                f"{self.options.discourse}/wb-ask-ai-link/events",
                data=body.encode(),
                method="POST",
                headers={"Api-Key": key, "Content-Type": "application/json"},
            )
            try:
                with urllib.request.urlopen(request, timeout=5) as response:
                    log(f"    событие {event}: {response.status}")
                    return
            except urllib.error.HTTPError as error:
                log(f"    событие {event}: {error.code}")
                if error.code not in (429, 500, 502, 503):
                    return
            except urllib.error.URLError as error:
                log(f"    событие {event}: связь недоступна ({error.reason})")
            if attempt < attempts:
                time.sleep(2 * attempt)

    def api_key(self):
        """
        Читает ключ API связи из файла при каждом событии: setup-dev его обновляет.
        """
        try:
            return Path(self.options.api_key_file).read_text().strip()
        except OSError:
            return ""


class StubHandler(BaseHTTPRequestHandler):
    """
    Обработчик запросов к модели и остановки хода.
    """

    server_version = "AskAiGatewayStub/0.2"
    gateway = None

    def log_message(self, format, *args):
        """
        Глушит встроенный журнал http.server: своих строк достаточно.
        """

    def do_POST(self):
        stop_match = STOP_PATH.match(self.path)
        if stop_match:
            self.handle_stop(urllib.parse.unquote(stop_match.group(1)))
        elif self.path.rstrip("/") == "/v1/chat/completions":
            self.handle_completion()
        else:
            self.send_error(404, "unknown path")

    def authorized(self):
        """
        Проверяет ключ модели, тот же, что шлёт Discourse AI.
        """
        expected = f"Bearer {self.gateway.options.model_key}"
        return self.headers.get("Authorization", "") == expected

    def handle_stop(self, request_id):
        if not self.authorized():
            self.send_error(401, "bad key")
            return
        result = self.gateway.stop(request_id)
        log(f"--- остановка {request_id}: {result}")
        self.send_json(202, {"request_id": request_id, "result": result})

    def handle_completion(self):
        length = int(self.headers.get("Content-Length") or 0)
        try:
            body = json.loads(self.rfile.read(length) or b"{}")
        except json.JSONDecodeError:
            self.send_error(400, "bad json")
            return
        if not self.authorized():
            self.send_error(401, "bad key")
            return

        ids = trusted_ids(self.headers)
        request_id = ids.get("request-id")
        log(f"--- запрос от {self.client_address[0]}, stream={body.get('stream')!r}")
        for name, value in sorted(ids.items()):
            log(f"    X-Ask-Ai-{name}: {value[:80]}")

        stream = bool(body.get("stream"))
        if not request_id:
            log("    не ход: заголовков X-Ask-Ai-* нет")
            self.deliver(stream, "Это ответ заглушки шлюза Ask AI на запрос без хода.")
            return

        role, turn = self.gateway.claim(request_id, ids.get("post-id", ""))
        log(f"    ход {request_id}: {role}")
        if role == "new":
            self.run_turn(turn, body, ids, stream)
        elif role == "repeat":
            self.repeat_turn(turn, stream)
        elif role == "early_stop":
            self.deliver(stream, "")
            self.gateway.send_event(request_id, "stopped", reason="user")
        else:
            reason = "busy" if role == "busy" else "already_answered"
            self.deliver(stream, "")
            self.gateway.send_event(request_id, "rejected", reason=reason)

    def run_turn(self, turn, body, ids, stream):
        """
        Ведёт ход: события по шагам, keep-alive в потоке, ответ одним куском в конце.
        """
        gateway = self.gateway
        gateway.send_event(turn.request_id, "accepted", started_at=now_iso())
        client = self.open_stream() if stream else None
        steps_done = 0
        for step, text in enumerate(STEP_TEXTS, start=1):
            gateway.send_event(turn.request_id, "status", text=text, step=step)
            client = self.wait_step(turn, client)
            if turn.stop_requested.is_set():
                break
            steps_done = step

        stopped = turn.stop_requested.is_set()
        if stopped:
            answer = (
                "Ход остановлен по запросу. Промежуточный итог заглушки: пройдено шагов "
                f"{steps_done} из {len(STEP_TEXTS)}."
            )
        else:
            answer = self.reply_text(body, ids)
        footer = urllib.parse.unquote(ids.get("reply-footer", "")).strip()
        if answer and footer:
            answer += f"\n\n[wrap={FOOTER_WRAP}]\n{footer}\n[/wrap]"

        turn.answer = answer
        turn.state = "stopped" if stopped else "answered"
        turn.done.set()
        if stream:
            self.finish_stream(client, answer)
        else:
            self.send_completion(answer)
        if stopped:
            gateway.send_event(turn.request_id, "stopped", reason="user")
        else:
            gateway.send_event(turn.request_id, "finished")
        log(f"--- ход {turn.request_id}: {turn.state}")

    def repeat_turn(self, turn, stream):
        """
        Повтор того же request_id: ждёт идущий ход и отдаёт его ответ в новый поток.
        """
        client = self.open_stream() if stream else None
        while not turn.done.wait(self.gateway.options.keepalive):
            client = self.keep_alive(client)
        if stream:
            self.finish_stream(client, turn.answer)
        else:
            self.send_completion(turn.answer)

    def wait_step(self, turn, client):
        """
        Ждёт один шаг хода, держа поток комментариями; прерывается остановкой.
        """
        deadline = time.monotonic() + self.gateway.options.delay
        while not turn.stop_requested.is_set():
            left = deadline - time.monotonic()
            if left <= 0:
                break
            turn.stop_requested.wait(min(left, self.gateway.options.keepalive))
            client = self.keep_alive(client)
        return client

    def reply_text(self, body, ids):
        """
        Собирает ответ заглушки: доверенные ID и что прошло через фильтр ников.
        """
        allowed = [name for name in ids.get("context-usernames", "").split(",") if name]
        question = last_user_text(body.get("messages") or [])
        kept, dropped, footers = filter_history(question, allowed)
        id_lines = "\n".join(
            f"- {name}: {value}" for name, value in sorted(ids.items()) if name != "reply-footer"
        )
        latest = question[question.find(LATEST_START):] if LATEST_START in question else question
        latest = latest.splitlines()[-1].strip()[:200] if latest.strip() else "(пусто)"
        dropped_part = ", ".join(sorted(set(dropped))) or "нет"
        return (
            "Это ответ заглушки шлюза Ask AI.\n\n"
            f"Доверенные ID из заголовков:\n{id_lines}\n\n"
            f"История темы: к модели допущено постов {len(kept)}, отброшено {len(dropped)} "
            f"(ники: {dropped_part}); подписей ИИ вырезано: {footers}.\n\n"
            f"Последний пост: {latest}"
        )

    def deliver(self, stream, answer):
        """
        Отдаёт ответ сразу: потоком или одним JSON.
        """
        if stream:
            self.finish_stream(self.open_stream(), answer)
        else:
            self.send_completion(answer)

    def open_stream(self):
        """
        Отправляет заголовки SSE; возвращает True, пока клиент на связи.
        """
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()
        return True

    def keep_alive(self, client):
        """
        Пишет комментарий SSE; после разрыва ход идёт дальше без записи.
        """
        if not client:
            return client
        try:
            self.wfile.write(b": keep-alive\n\n")
            self.wfile.flush()
            return True
        except (BrokenPipeError, ConnectionResetError):
            log("    клиент закрыл соединение, ход продолжается")
            return False

    def finish_stream(self, client, answer):
        """
        Пишет ответ одним фрагментом, конец потока и [DONE].
        """
        if not client:
            return
        request_id = f"chatcmpl-{uuid.uuid4().hex[:12]}"
        events = []
        if answer:
            events.append(self.chunk(request_id, {"content": answer}))
        events.append(self.chunk(request_id, {}, finish_reason="stop"))
        try:
            for event in events:
                self.wfile.write(f"data: {json.dumps(event, ensure_ascii=False)}\n\n".encode())
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            log("    клиент закрыл соединение до ответа")

    def chunk(self, request_id, delta, finish_reason=None):
        """
        Возвращает фрагмент формата chat.completion.chunk.
        """
        return {
            "id": request_id,
            "object": "chat.completion.chunk",
            "created": int(time.time()),
            "model": MODEL_NAME,
            "choices": [{"index": 0, "delta": delta, "finish_reason": finish_reason}],
        }

    def send_completion(self, answer):
        """
        Отдаёт обычный (не потоковый) ответ одним JSON.
        """
        self.send_json(
            200,
            {
                "id": f"chatcmpl-{uuid.uuid4().hex[:12]}",
                "object": "chat.completion",
                "created": int(time.time()),
                "model": MODEL_NAME,
                "choices": [
                    {
                        "index": 0,
                        "message": {"role": "assistant", "content": answer},
                        "finish_reason": "stop",
                    }
                ],
                "usage": {"prompt_tokens": 10, "completion_tokens": 20, "total_tokens": 30},
            },
        )

    def send_json(self, status, payload):
        """
        Отдаёт JSON с кодом ответа.
        """
        encoded = json.dumps(payload, ensure_ascii=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(encoded)))
        self.end_headers()
        self.wfile.write(encoded)


def main():
    parser = argparse.ArgumentParser(description=__doc__.strip().splitlines()[0])
    parser.add_argument("--host", default="172.17.0.1",
                        help="адрес для приёма (по умолчанию мост docker0)")
    parser.add_argument("--port", type=int, default=8008)
    parser.add_argument("--discourse", default="http://localhost:3000",
                        help="адрес форума для событий хода")
    parser.add_argument("--api-key-file", required=True,
                        help="файл с ключом API связи для событий")
    parser.add_argument("--model-key", default="stub-key",
                        help="ключ модели, который шлёт Discourse AI")
    parser.add_argument("--delay", type=float, default=10.0,
                        help="длина шага хода, секунд; status не чаще раза в шаг")
    parser.add_argument("--keepalive", type=float, default=5.0,
                        help="как часто писать : keep-alive, секунд")
    parser.add_argument("--max-turns", type=int, default=2,
                        help="одновременных ходов, сверх — rejected")
    parser.add_argument("--ttl", type=float, default=15 * 60,
                        help="сколько помнить ходы и ранние остановки, секунд")
    options = parser.parse_args()

    StubHandler.gateway = Gateway(options)
    server = ThreadingHTTPServer((options.host, options.port), StubHandler)
    server.daemon_threads = True
    log(f"заглушка слушает http://{options.host}:{options.port}/v1/chat/completions")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        log("остановка")
    return 0


if __name__ == "__main__":
    sys.exit(main())
