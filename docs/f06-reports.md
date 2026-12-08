# Отчёты Ask AI (F06)

Комментарий автора темы к ответу бота («Не помогло») связь хранит в поле
поста `wb_ask_ai_link_feedback`, клиентам оно не отдаётся. Отчёты — три
запроса Data Explorer по штатным таблицам Discourse и журналу запросов
Discourse AI (`ai_api_audit_logs`, по умолчанию хранится 180 дней); своих
таблиц нет. Запрос сохраняют в Data Explorer один раз, дальше период задают
полями `start_date` и `end_date` (пусто — последние 7 дней, время UTC), а
результат выгружают в CSV или JSON. Запрос можно открыть группе инженеров
(`/g/<группа>/reports`) или присылать по расписанию автоматизацией
«Recurring Data Explorer result PM».

Ответ шлюза — пост бота на модели агента связи (поле `ai_llm_model_id`), какой бы
агент его ни написал; это та же проверка, по которой связь показывает блок оценки.

Инженер в отчётах — участник групп `wb_ask_ai_link_context_groups`,
написавший в теме обычный пост. Оценка — текущая реакция автора темы из
пары `wb_ask_ai_feedback_reactions` плагина интерфейса `wb-ask-ai-ui`.

**Ask AI: сводка** — одна строка: темы, где шлюз ответил за период, из них
решённые, нерешённые и с инженером; ответы, «Помогло», «Не помогло»;
неудачные запросы к шлюзу.

```sql
-- [params]
-- null date :start_date
-- null date :end_date

WITH settings AS (
  SELECT
    (
      SELECT model.id::text
      FROM ai_agents agent
      JOIN llm_models model ON model.id = COALESCE(
        agent.default_llm_id,
        NULLIF((SELECT value FROM site_settings WHERE name = 'ai_default_llm_model'), '')::bigint
      )
      WHERE agent.id::text = (SELECT value FROM site_settings WHERE name = 'wb_ask_ai_link_agent_id')
        AND model.provider = 'vllm'
    ) AS llm_id,
    string_to_array(
      (SELECT value FROM site_settings WHERE name = 'wb_ask_ai_link_context_groups'), '|'
    )::int[] AS engineer_groups,
    string_to_array(
      COALESCE(
        (SELECT value FROM site_settings WHERE name = 'wb_ask_ai_feedback_reactions'), '+1|-1'
      ),
      '|'
    ) AS reactions
),
period AS (
  SELECT COALESCE(:start_date, CURRENT_DATE - 6)::timestamp AS since,
         (COALESCE(:end_date, CURRENT_DATE) + 1)::timestamp AS till
),
answers AS (
  SELECT p.id, p.topic_id, t.user_id AS asker_id, r.reaction_value
  FROM posts p
  JOIN topics t ON t.id = p.topic_id AND t.deleted_at IS NULL
  JOIN post_custom_fields llm ON llm.post_id = p.id AND llm.name = 'ai_llm_model_id'
  JOIN settings ON llm.value = settings.llm_id
  JOIN period ON p.created_at >= period.since AND p.created_at < period.till
  LEFT JOIN discourse_reactions_reaction_users ru ON ru.post_id = p.id AND ru.user_id = t.user_id
  LEFT JOIN discourse_reactions_reactions r ON r.id = ru.reaction_id
  WHERE p.deleted_at IS NULL
),
dialogs AS (
  SELECT DISTINCT
    answers.topic_id,
    EXISTS (
      SELECT 1 FROM discourse_solved_solved_topics solved WHERE solved.topic_id = answers.topic_id
    ) AS solved,
    EXISTS (
      SELECT 1
      FROM posts engineer_post
      JOIN group_users member ON member.user_id = engineer_post.user_id
      WHERE engineer_post.topic_id = answers.topic_id
        AND engineer_post.post_type = 1
        AND engineer_post.deleted_at IS NULL
        AND engineer_post.user_id > 0
        AND engineer_post.user_id <> answers.asker_id
        AND member.group_id = ANY (settings.engineer_groups)
    ) AS engineer_joined
  FROM answers, settings
)
SELECT
  (SELECT count(*) FROM dialogs) AS topics,
  (SELECT count(*) FROM dialogs WHERE solved) AS topics_solved,
  (SELECT count(*) FROM dialogs WHERE NOT solved) AS topics_unsolved,
  (SELECT count(*) FROM dialogs WHERE engineer_joined) AS topics_with_engineer,
  (SELECT count(*) FROM answers) AS answers,
  (SELECT count(*) FROM answers, settings WHERE reaction_value = settings.reactions[1]) AS helped,
  (SELECT count(*) FROM answers, settings WHERE reaction_value = settings.reactions[2]) AS not_helped,
  (
    SELECT count(*)
    FROM ai_api_audit_logs log
    JOIN period ON log.created_at >= period.since AND log.created_at < period.till
    WHERE log.feature_context -> 'wb_ask_ai_link' IS NOT NULL
      AND (
        (log.response_status IS NOT NULL AND log.response_status NOT BETWEEN 200 AND 299)
        OR (log.response_status IS NULL AND COALESCE(log.response_tokens, 0) <= 0)
      )
  ) AS failed_requests
```

**Ask AI: ответы** — реестр ответов шлюза за период: ответ и тема ссылками,
оценка, комментарий, «Решено», инженер. `only_not_helped` оставляет только
«Не помогло»; `sample` больше нуля — столько случайных ответов для
выборочной проверки. Сменив оценку на «Помогло», автор уводит ответ из
«Не помогло», а комментарий остаётся.

```sql
-- [params]
-- null date :start_date
-- null date :end_date
-- boolean :only_not_helped = false
-- int :sample = 0

WITH settings AS (
  SELECT
    (
      SELECT model.id::text
      FROM ai_agents agent
      JOIN llm_models model ON model.id = COALESCE(
        agent.default_llm_id,
        NULLIF((SELECT value FROM site_settings WHERE name = 'ai_default_llm_model'), '')::bigint
      )
      WHERE agent.id::text = (SELECT value FROM site_settings WHERE name = 'wb_ask_ai_link_agent_id')
        AND model.provider = 'vllm'
    ) AS llm_id,
    string_to_array(
      (SELECT value FROM site_settings WHERE name = 'wb_ask_ai_link_context_groups'), '|'
    )::int[] AS engineer_groups,
    string_to_array(
      COALESCE(
        (SELECT value FROM site_settings WHERE name = 'wb_ask_ai_feedback_reactions'), '+1|-1'
      ),
      '|'
    ) AS reactions
),
period AS (
  SELECT COALESCE(:start_date, CURRENT_DATE - 6)::timestamp AS since,
         (COALESCE(:end_date, CURRENT_DATE) + 1)::timestamp AS till
)
SELECT
  p.id AS post_id,
  p.topic_id,
  p.created_at AS answered_at,
  CASE r.reaction_value
    WHEN settings.reactions[1] THEN 'помогло'
    WHEN settings.reactions[2] THEN 'не помогло'
  END AS rating,
  feedback.value::json ->> 'comment' AS comment,
  EXISTS (
    SELECT 1 FROM discourse_solved_solved_topics solved WHERE solved.topic_id = p.topic_id
  ) AS solved,
  EXISTS (
    SELECT 1
    FROM posts engineer_post
    JOIN group_users member ON member.user_id = engineer_post.user_id
    WHERE engineer_post.topic_id = p.topic_id
      AND engineer_post.post_type = 1
      AND engineer_post.deleted_at IS NULL
      AND engineer_post.user_id > 0
      AND engineer_post.user_id <> t.user_id
      AND member.group_id = ANY (settings.engineer_groups)
  ) AS engineer_joined
FROM posts p
JOIN topics t ON t.id = p.topic_id AND t.deleted_at IS NULL
JOIN post_custom_fields llm ON llm.post_id = p.id AND llm.name = 'ai_llm_model_id'
JOIN settings ON llm.value = settings.llm_id
JOIN period ON p.created_at >= period.since AND p.created_at < period.till
LEFT JOIN discourse_reactions_reaction_users ru ON ru.post_id = p.id AND ru.user_id = t.user_id
LEFT JOIN discourse_reactions_reactions r ON r.id = ru.reaction_id
LEFT JOIN post_custom_fields feedback
  ON feedback.post_id = p.id AND feedback.name = 'wb_ask_ai_link_feedback'
WHERE p.deleted_at IS NULL
  AND (NOT :only_not_helped OR r.reaction_value = settings.reactions[2])
ORDER BY CASE WHEN :sample > 0 THEN random() END, p.created_at DESC
LIMIT CASE WHEN :sample > 0 THEN :sample END
```

**Ask AI: ошибки** — неудачные запросы Discourse AI к шлюзу за период: тема,
пост с вопросом, код ответа (пусто — шлюз не ответил), длительность и
`request_id` хода для поиска в журнале шлюза. Сбой, о котором шлюз сообщил
уже после ответа 200, здесь не виден — его ищут в журнале шлюза.

```sql
-- [params]
-- null date :start_date
-- null date :end_date

WITH period AS (
  SELECT COALESCE(:start_date, CURRENT_DATE - 6)::timestamp AS since,
         (COALESCE(:end_date, CURRENT_DATE) + 1)::timestamp AS till
)
SELECT
  log.topic_id,
  log.post_id,
  log.created_at,
  log.response_status,
  log.duration_msecs,
  log.feature_context -> 'wb_ask_ai_link' ->> 'request_id' AS request_id
FROM ai_api_audit_logs log
JOIN period ON log.created_at >= period.since AND log.created_at < period.till
WHERE log.feature_context -> 'wb_ask_ai_link' IS NOT NULL
  AND (
    (log.response_status IS NOT NULL AND log.response_status NOT BETWEEN 200 AND 299)
    OR (log.response_status IS NULL AND COALESCE(log.response_tokens, 0) <= 0)
  )
ORDER BY log.created_at DESC
```
