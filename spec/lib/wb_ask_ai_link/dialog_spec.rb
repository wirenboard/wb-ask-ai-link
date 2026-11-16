# frozen_string_literal: true

RSpec.describe WbAskAiLink::Dialog do
  fab!(:gateway_model, :vllm_model)
  fab!(:agent) do
    Fabricate(
      :ai_agent,
      default_llm: gateway_model,
      allowed_group_ids: [Group::AUTO_GROUPS[:everyone]],
      allow_topic_mentions: true,
    ).tap(&:ensure_user!)
  end
  fab!(:author) { Fabricate(:user, trust_level: TrustLevel[0], refresh_auto_groups: true) }
  fab!(:topic) { Fabricate(:topic, user: author) }
  fab!(:question) { Fabricate(:post, topic:, user: author) }

  before do
    SiteSetting.discourse_ai_enabled = true
    enable_current_plugin
    SiteSetting.wb_ask_ai_link_agent_id = agent.id
    SiteSetting.ai_bot_allowed_groups = Group::AUTO_GROUPS[:trust_level_0].to_s
    SiteSetting.ai_bot_enabled = true
  end

  def write(user = author, raw: "Спасибо, а что проверить дальше?", **attributes)
    PostCreator.create!(user, topic_id: topic.id, raw:, **attributes)
  end

  def mark_dialog
    topic.upsert_custom_fields(WbAskAiLink::DIALOG_AGENT_FIELD => agent.id)
  end

  def dialog_marked?
    topic.reload.custom_fields[WbAskAiLink::DIALOG_AGENT_FIELD].present?
  end

  def gateway_jobs
    Jobs::WbAskAiLinkReply.jobs.map { |job| job["args"].first["post_id"] }
  end

  def discourse_ai_jobs
    Jobs::CreateAiReply.jobs.map { |job| job["args"].first["post_id"] }
  end

  def turn_events(&block)
    MessageBus.track_publish(WbAskAiLink::TurnEvents.channel(topic.id), &block).map(&:data)
  end

  it "lets a new user talk in their own topic past the new user reply limits" do
    SiteSetting.newuser_max_replies_per_topic = 1
    SiteSetting.max_consecutive_replies = 1

    expect { 2.times { write } }.not_to raise_error
  end

  it "marks the topic when its author calls the bot and leaves the reply to Discourse AI" do
    post = write(raw: "@#{agent.user.username} помоги с сетью")

    expect(dialog_marked?).to eq(true)
    expect(gateway_jobs).not_to include(post.id)
    expect(discourse_ai_jobs).to include(post.id)
  end

  it "marks nothing on a call by another user or by an author without access" do
    write(Fabricate(:user, refresh_auto_groups: true), raw: "@#{agent.user.username} и мне")
    expect(dialog_marked?).to eq(false)

    SiteSetting.ai_bot_allowed_groups = Group::AUTO_GROUPS[:staff].to_s
    write(raw: "@#{agent.user.username} помоги")
    expect(dialog_marked?).to eq(false)
  end

  it "continues a dialog: a post of the author without a call gets a queued reply" do
    mark_dialog

    events = MessageBus.track_publish(WbAskAiLink::TurnEvents.channel(topic.id)) { write }

    post = topic.posts.last
    expect(gateway_jobs).to eq([post.id])
    expect(events.sole.data).to include("event" => "queued", "post_id" => post.id)
  end

  it "leaves a call inside the dialog to Discourse AI" do
    mark_dialog
    bot_post = Fabricate(:post, topic:, user: agent.user)

    mention = write(raw: "@#{agent.user.username} а ещё?")
    reply = write(raw: "Ответ боту", reply_to_post_number: bot_post.post_number)

    expect(gateway_jobs).to be_empty
    expect(discourse_ai_jobs).to include(mention.id, reply.id)
  end

  it "answers a reply to the bot itself when the agent does not allow topic mentions" do
    agent.update!(allow_topic_mentions: false)
    mark_dialog
    bot_post = Fabricate(:post, topic:, user: agent.user)

    reply = write(raw: "Ответ боту", reply_to_post_number: bot_post.post_number)

    expect(gateway_jobs).to eq([reply.id])
  end

  it "leaves a call to another AI bot to Discourse AI" do
    mark_dialog
    other_agent =
      Fabricate(
        :ai_agent,
        default_llm: gateway_model,
        allowed_group_ids: [Group::AUTO_GROUPS[:everyone]],
        allow_topic_mentions: true,
      ).tap(&:ensure_user!)

    post = write(raw: "@#{other_agent.user.username} а ты что скажешь?")

    expect(gateway_jobs).to be_empty
    expect(discourse_ai_jobs).to include(post.id)
  end

  it "does not answer an old question merged into the dialog" do
    mark_dialog
    old_topic = Fabricate(:topic, user: author)
    old_question = Fabricate(:post, topic: old_topic, user: author)

    old_topic.move_posts(Fabricate(:admin), [old_question.id], destination_topic_id: topic.id)

    expect(gateway_jobs).to be_empty
  end

  it "asks the author for consent when the dialog goes on without it" do
    mark_dialog
    SiteSetting.wb_ask_ai_link_consent_group = Fabricate(:group).id.to_s

    events = turn_events { write }

    expect(gateway_jobs).to be_empty
    expect(events.sole).to include("event" => "consent_required", "user_id" => author.id)
  end

  it "lets the job drop a continuation once the topic got solved" do
    mark_dialog
    post = write
    job_args = Jobs::WbAskAiLinkReply.jobs.last["args"].first
    Fabricate(:solved_topic, topic:, answer_post: question)

    events = turn_events { Jobs::WbAskAiLinkReply.new.execute(job_args.symbolize_keys) }

    expect(events.sole).to include("event" => "failed", "reason" => "not_allowed")
    expect(WbAskAiLink::TurnEvents.turn_for(post)).to be_nil
  end

  it "frees the post and reports the turn when queuing the reply fails" do
    mark_dialog
    allow(Jobs).to receive(:enqueue).and_call_original
    allow(Jobs).to receive(:enqueue).with(:wb_ask_ai_link_reply, any_args).and_raise(
      Redis::CannotConnectError,
    )

    events = turn_events { write }

    post = topic.posts.last
    expect(events.map { |event| event["event"] }).to eq(%w[queued failed])
    expect(WbAskAiLink::Reply.current?(post.id, nil)).to eq(true)
  end

  it "does not continue for other users, unmarked, solved or closed topics, or when switched off" do
    write
    expect(gateway_jobs).to be_empty

    mark_dialog
    write(Fabricate(:user, refresh_auto_groups: true))
    expect(gateway_jobs).to be_empty

    SiteSetting.wb_ask_ai_link_continue_dialog = false
    write
    expect(gateway_jobs).to be_empty

    SiteSetting.wb_ask_ai_link_continue_dialog = true
    Fabricate(:solved_topic, topic:, answer_post: question)
    write
    expect(gateway_jobs).to be_empty

    topic.solved.destroy!
    expect(described_class.continues?(question.reload)).to eq(true)
    topic.update!(closed: true)
    expect(described_class.continues?(question.reload)).to eq(false)
  end

  it "stops continuing once an engineer from the context groups writes in the topic" do
    mark_dialog
    engineer = Fabricate(:user, refresh_auto_groups: true)
    engineers = Fabricate(:group)
    engineers.add(engineer)
    engineers.add(author)
    engineers.add(Discourse.system_user)
    SiteSetting.wb_ask_ai_link_context_groups = engineers.id.to_s

    write
    write(Fabricate(:moderator))
    Fabricate(:post, topic:, user: Discourse.system_user)
    Fabricate(:post, topic:, user: engineer, post_type: Post.types[:whisper])
    expect(described_class.continues?(question.reload)).to eq(true)

    write(engineer)
    expect(described_class.continues?(question.reload)).to eq(false)

    SiteSetting.wb_ask_ai_link_context_groups = ""
    expect(described_class.continues?(question.reload)).to eq(true)
  end

  it "lets the job drop a continuation once an engineer wrote while it waited" do
    mark_dialog
    engineers = Fabricate(:group)
    engineer = Fabricate(:user, refresh_auto_groups: true)
    engineers.add(engineer)
    SiteSetting.wb_ask_ai_link_context_groups = engineers.id.to_s
    post = write
    job_args = Jobs::WbAskAiLinkReply.jobs.last["args"].first
    write(engineer)

    events = turn_events { Jobs::WbAskAiLinkReply.new.execute(job_args.symbolize_keys) }

    expect(events.sole).to include("event" => "failed", "reason" => "not_allowed")
    expect(WbAskAiLink::TurnEvents.turn_for(post)).to be_nil
  end
end
