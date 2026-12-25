# frozen_string_literal: true

RSpec.describe "Personal messages to the gateway agent" do
  fab!(:gateway_model, :vllm_model)
  fab!(:agent) do
    Fabricate(
      :ai_agent,
      default_llm: gateway_model,
      allowed_group_ids: [Group::AUTO_GROUPS[:everyone]],
      allow_personal_messages: true,
    ).tap(&:ensure_user!)
  end
  fab!(:author) { Fabricate(:user, refresh_auto_groups: true) }
  fab!(:consent_group, :group)

  let(:requests) { [] }

  before do
    SiteSetting.discourse_ai_enabled = true
    enable_current_plugin
    SiteSetting.wb_ask_ai_link_agent_id = agent.id
    SiteSetting.ai_bot_allowed_groups = Group::AUTO_GROUPS[:trust_level_0].to_s
    SiteSetting.ai_bot_enabled = true
    WbAskAiLink::RequestHeadersProvider.register!
    Jobs.run_immediately!
    allow(WbAskAiLink::Reply).to receive(:sleep)
    stub_gateway
  end

  # Like the gateway: an empty text for the title request, an answer for the rest.
  def stub_gateway(status: 200, answer: "Ответ шлюза")
    stub_request(:post, gateway_model.url).to_return do |request|
      requests << request if request.headers.key?("X-Ask-Ai-Request-Id")
      title = request.body.include?("titlebot")
      { status:, body: title ? { choices: [message: { content: "" }] }.to_json : streamed(answer) }
    end
  end

  def streamed(text)
    chunk = { id: "cmpl", choices: [{ index: 0, delta: { content: text }, finish_reason: nil }] }
    done = { id: "cmpl", choices: [{ index: 0, delta: {}, finish_reason: "stop" }] }
    "data: #{chunk.to_json}\n\ndata: #{done.to_json}\n\ndata: [DONE]\n\n"
  end

  def start(user = author, to: agent.user, raw: "Реле WB-MR6C не щёлкает, что проверить?")
    PostCreator.create!(
      user,
      title: "Личный разговор с ботом",
      raw:,
      archetype: Archetype.private_message,
      target_usernames: to.username,
    )
  end

  def write(topic, user = author, raw: "Питание есть, индикатор горит")
    PostCreator.create!(user, topic_id: topic.id, raw:)
  end

  def bot_texts(topic)
    topic.posts.where(user_id: agent.user_id).order(:post_number).pluck(:raw)
  end

  def dialog(request)
    messages = JSON.parse(request.body)["messages"]
    messages.filter_map do |message|
      message.values_at("role", "content") if message["role"] != "system"
    end
  end

  def events_of(&block)
    MessageBus
      .track_publish(&block)
      .select { |message| message.channel.start_with?(WbAskAiLink::TurnEvents::CHANNEL_PREFIX) }
  end

  it "answers every message by a whole post, with the dialog so far in the request" do
    topic = nil
    events = events_of { topic = start.topic }
    expect(events.map { |event| event.data["event"] }).to eq(%w[queued started answered])
    expect(bot_texts(topic)).to eq(["Ответ шлюза"])

    write(topic)
    expect(bot_texts(topic)).to eq(["Ответ шлюза", "Ответ шлюза"])
    expect(requests.last.headers).to include(
      "X-Ask-Ai-Private" => "1",
      "X-Ask-Ai-Context-Usernames" => "#{author.username},User",
    )
    # The form the gateway knows a personal message by: a message with a role per post.
    expect(dialog(requests.last)).to eq(
      [
        ["user", "#{author.username}: Реле WB-MR6C не щёлкает, что проверить?"],
        ["assistant", "Ответ шлюза"],
        ["user", "#{author.username}: Питание есть, индикатор горит"],
      ],
    )
  end

  it "sends the message as other plugins left it soon after its creation" do
    rewritten = "Архив перенесён в заметку для сотрудников"
    allow(WbAskAiLink::Reply).to receive(:sleep) { Post.last.update!(raw: rewritten) }

    expect(bot_texts(start.topic)).to eq(["Ответ шлюза"])
    expect(dialog(requests.sole)).to eq([["user", "#{author.username}: #{rewritten}"]])
  end

  it "names the dialog by its first message when the gateway gives no title" do
    expect(start.topic.reload.title).to eq("Реле WB-MR6C не щёлкает, что проверить?")
    expect(WebMock).to have_requested(:post, gateway_model.url).with(body: /titlebot/).once
  end

  it "names the dialog when its first answer is to a later message" do
    Jobs.run_later!
    topic = start.topic
    Jobs.run_immediately!

    write(topic)
    expect(bot_texts(topic)).to eq(["Ответ шлюза"])
    expect(topic.reload.title).to eq("Реле WB-MR6C не щёлкает, что проверить?")

    topic.update!(title: "Название от автора лички")
    write(topic, raw: "Ещё один вопрос про реле")
    expect(topic.reload.title).to eq("Название от автора лички")
  end

  it "posts nothing when a later message is stopped before its request" do
    topic = start.topic
    Jobs.run_later!
    question = write(topic)
    allow(WbAskAiLink::Reply).to receive(:sleep) { WbAskAiLink::Reply.stop(question) }

    job = Jobs::WbAskAiLinkReply.jobs.sole["args"].first.symbolize_keys
    expect { Jobs::WbAskAiLinkReply.new.execute(job) }.not_to change { bot_texts(topic) }
    expect(requests.size).to eq(1)
  end

  it "keeps a long dialog without asking the gateway to compress it" do
    gateway_model.update!(max_prompt_tokens: 8000)
    topic = start.topic
    6.times { |number| write(topic, raw: "Журнал #{number}: #{"реле щёлкнуло " * 150}") }

    expect(bot_texts(topic).size).to eq(7)
    expect(dialog(requests.last).map(&:last).join).to include("Журнал 4", "Журнал 5")
    expect(WebMock).not_to have_requested(:post, gateway_model.url).with(body: /Summarize the/)
  end

  it "asks for consent once instead of answering and posts nothing" do
    SiteSetting.wb_ask_ai_link_consent_group = consent_group.id.to_s

    question = nil
    events = events_of { question = start(raw: "@#{agent.user.username} реле не щёлкает") }

    expect(events.map { |event| event.data["event"] }).to eq(["consent_required"])
    expect(events.sole.user_ids).to eq([author.id])
    expect(question.topic.posts.count).to eq(1)
    expect(requests).to be_empty
    expect(WbAskAiLink::Consent.requested_post_id(question.topic_id, author)).to eq(question.id)
  end

  it "asks for consent again when the author lost the access along with it" do
    SiteSetting.wb_ask_ai_link_consent_group = consent_group.id.to_s
    agent.update!(allowed_group_ids: [consent_group.id])
    WbAskAiLink::Consent.give!(author)
    topic = start.topic
    WbAskAiLink::Consent.revoke!(author)

    events = events_of { write(topic, User.find(author.id)) }
    expect(events.map { |event| event.data["event"] }).to eq(["consent_required"])
    expect(requests.size).to eq(1)

    guest = Fabricate(:user, refresh_auto_groups: true)
    topic.topic_allowed_users.create!(user: guest)
    expect(events_of { write(topic, guest) }).to be_empty
  end

  it "answers no guest and keeps silent once a guest wrote" do
    guest = Fabricate(:user, refresh_auto_groups: true)
    topic = start.topic
    topic.topic_allowed_users.create!(user: guest)

    write(topic, guest, raw: "@#{agent.user.username} у меня так же")
    write(topic)
    expect(requests.size).to eq(1)
  end

  it "answers a message a guest wrote after, but not once an engineer joined" do
    engineer = Fabricate(:user, refresh_auto_groups: true)
    Jobs.run_later!
    question = start
    question.topic.topic_allowed_users.create!(user: engineer)
    write(question.topic, engineer, raw: "Посмотрю сам, пришлите архив")

    expect(WbAskAiLink::Dialog.continues?(question)).to eq(true)
    SiteSetting.wb_ask_ai_link_context_groups = Fabricate(:group, users: [engineer]).id.to_s
    expect(WbAskAiLink::Dialog.continues?(question)).to eq(false)
  end

  describe "the retry button of Discourse AI" do
    fab!(:guest) { Fabricate(:user, refresh_auto_groups: true) }

    def retry_answer(question, answer, user: author)
      stub_gateway(answer: "Новый ответ")
      Jobs::CreateAiReply.new.execute(
        post_id: question.id,
        bot_user_id: agent.user_id,
        agent_id: agent.id,
        authorization_user_id: author.id,
        visibility_user_id: user.id,
        reply_post_id: answer.id,
      )
      answer.reload.raw
    end

    it "puts a new answer in place of the old one" do
      topic = start.topic
      expect(retry_answer(topic.first_post, topic.posts.last)).to eq("Новый ответ")
    end

    it "keeps the name the author gave to the dialog" do
      Jobs.run_later!
      topic = start.topic
      Jobs.run_immediately!
      question = write(topic)
      topic.reload.update!(title: "Название от автора лички")

      expect(retry_answer(question, topic.posts.last)).to eq("Новый ответ")
      expect(topic.reload.title).to eq("Название от автора лички")
    end

    it "keeps the answer when the consent is withdrawn, whoever presses the button" do
      topic = start.topic
      SiteSetting.wb_ask_ai_link_consent_group = consent_group.id.to_s
      admin = Fabricate(:admin).tap { |user| WbAskAiLink::Consent.give!(user) }

      [author, admin].each do |user|
        expect(retry_answer(topic.first_post, topic.posts.last, user:)).to eq("Ответ шлюза")
      end
      expect(requests.size).to eq(1)
    end

    it "keeps the answer when a guest's post stands before the button" do
      topic = start.topic
      answer = topic.posts.last
      topic.topic_allowed_users.create!(user: guest)

      expect(retry_answer(write(topic, guest), answer)).to eq("Ответ шлюза")
      expect(requests.size).to eq(1)
    end
  end

  it "reports a failed turn without a post and lets the author repeat the first message" do
    stub_gateway(status: 503)
    Jobs.run_later!
    question = start
    job = Jobs::WbAskAiLinkReply.new

    events =
      events_of do
        expect {
          job.execute(Jobs::WbAskAiLinkReply.jobs.sole["args"].first.symbolize_keys)
        }.to raise_error(DiscourseAi::Completions::Endpoints::Base::CompletionFailed)
      end
    expect(events.last.data).to include("event" => "failed", "reason" => "gateway_unavailable")
    expect(question.topic.posts.count).to eq(1)

    expect(WbAskAiLink::Reply.button_error(question, author)).to eq(nil)
  end

  it "takes no personal message the agent is not in or may not answer" do
    letter = start(to: Fabricate(:user, refresh_auto_groups: true))
    expect(WbAskAiLink::Reply.button_error(letter, author)).to eq("cannot_ask")

    question = start
    agent.update!(allow_personal_messages: false)
    expect(WbAskAiLink::Dialog.continues?(question)).to eq(false)
    expect { write(question.topic) }.not_to change { requests.size }
  end

  it "answers in someone's correspondence with each post under its username, as in a topic" do
    friend = Fabricate(:user, refresh_auto_groups: true)
    topic = start(to: friend).topic
    write(topic, friend, raw: "Адрес объекта: Лесная, 5")
    write(topic, raw: "@#{agent.user.username} что проверить?")

    expect(requests.sole.headers["X-Ask-Ai-Context-Usernames"]).to eq("#{author.username},User")
    text = dialog(requests.sole).sole.last
    # The gateway knows the form of a topic by these lines and drops posts of other usernames.
    expect(text).to start_with("You are operating in a Discourse forum.")
    expect(text).to include(
      "\n\n#{friend.username}: (just now) Адрес объекта: Лесная, 5\n\n",
      "Latest post is by #{author.username} who just posted:\n@#{agent.user.username} что проверить?",
    )

    first_call = start(to: friend, raw: "@#{agent.user.username} что проверить у реле?")
    [topic, first_call.topic].each do |correspondence|
      expect(bot_texts(correspondence)).to eq(["Ответ шлюза"])
      expect(correspondence.reload.title).to eq("Личный разговор с ботом")
    end
  end

  it "leaves a call in someone's correspondence to Discourse AI, with the consent request" do
    friend = Fabricate(:user, refresh_auto_groups: true)
    topic = start(to: friend).topic
    Jobs.run_later!

    calls = [write(topic, friend, raw: "@#{agent.user.username} что проверить?"), write(topic)]
    expect(Jobs::CreateAiReply.jobs.map { |job| job["args"].first["post_id"] }).to eq(
      calls.map(&:id),
    )
    expect(Jobs::WbAskAiLinkReply.jobs).to be_empty

    SiteSetting.wb_ask_ai_link_consent_group = consent_group.id.to_s
    events = events_of { write(topic, friend, raw: "@#{agent.user.username} а ещё что?") }
    expect(events.sole.data).to include("event" => "consent_required", "user_id" => friend.id)

    job = Jobs::CreateAiReply.jobs.last["args"].first.symbolize_keys
    expect { Jobs::CreateAiReply.new.execute(job) }.not_to change { topic.posts.count }
    expect(requests).to be_empty
  end

  it "leaves other agents, and all of them when switched off, to Discourse AI" do
    other_agent =
      Fabricate(
        :ai_agent,
        default_llm: gateway_model,
        allowed_group_ids: [Group::AUTO_GROUPS[:everyone]],
        allow_personal_messages: true,
      ).tap(&:ensure_user!)
    Jobs.run_later!

    questions = [start(to: other_agent.user)]
    questions << write(start.topic, raw: "@#{other_agent.user.username} а ты что скажешь?")
    run_replies
    expect(Jobs::WbAskAiLinkReply.jobs.size).to eq(1)
    SiteSetting.wb_ask_ai_link_enabled = false
    questions << start(raw: "Вопрос при выключенной связи")
    run_replies

    answers = questions.map { |question| question.topic.posts.last }
    expect(answers.map(&:raw)).to all(eq("Ответ шлюза"))
    expect(WbAskAiLink::Reply).not_to have_received(:sleep)
    expect(Jobs::WbAskAiLinkReply.jobs.size).to eq(1)
  end

  def run_replies
    Jobs::CreateAiReply.jobs.each do |job|
      Jobs::CreateAiReply.new.execute(job["args"].first.symbolize_keys)
    end
    Jobs::CreateAiReply.clear
  end
end
