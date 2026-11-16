# frozen_string_literal: true

RSpec.describe WbAskAiLink::EventsController do
  fab!(:admin)
  fab!(:author, :user)
  fab!(:topic) { Fabricate(:topic, user: author) }
  fab!(:question) { Fabricate(:post, topic:, user: author) }

  let(:scoped_key) do
    Fabricate(
      :api_key,
      user: admin,
      api_key_scopes: [ApiKeyScope.new(resource: "wb_ask_ai_link", action: "post_event")],
    )
  end
  let(:request_id) { SecureRandom.uuid }

  before do
    SiteSetting.discourse_ai_enabled = true
    enable_current_plugin
    start_turn(question, request_id)
  end

  def start_turn(post, id)
    turn = { "request_id" => id, "topic_id" => post.topic_id, "post_id" => post.id }
    turn["user_id"] = post.user_id
    WbAskAiLink::Turn.remember(turn)
    WbAskAiLink::TurnEvents.started(turn)
  end

  def post_event(key: scoped_key, **body)
    headers = key ? { "Api-Key" => key.key, "Api-Username" => key.user.username } : {}
    post "/wb-ask-ai-link/events.json", params: body, headers:, as: :json
  end

  def published_events(topic_id = topic.id, &block)
    MessageBus.track_publish(WbAskAiLink::TurnEvents.channel(topic_id), &block)
  end

  it "publishes the event with IDs from Redis and keeps it as the turn's last event" do
    messages =
      published_events do
        post_event(
          request_id:,
          event: "status",
          text: "Читаю шаблон wb-mqtt-serial",
          step: 12,
          ts: "2026-11-09T10:00:00Z",
          post_id: 999,
          error_id: "ignored",
        )
      end

    expect(response.status).to eq(200)
    expect(messages.sole.data).to eq(
      "event" => "status",
      "request_id" => request_id,
      "post_id" => question.id,
      "user_id" => author.id,
      "text" => "Читаю шаблон wb-mqtt-serial",
      "step" => 12,
      "ts" => "2026-11-09T10:00:00Z",
    )

    sign_in(author)
    get "/t/#{topic.id}.json"
    turn = response.parsed_body["wb_ask_ai_link_turns"].sole
    expect(turn).to include("post_id" => question.id, "request_id" => request_id)
    expect(turn["event"]).to include("event" => "status", "text" => "Читаю шаблон wb-mqtt-serial")
  end

  it "answers 409 to any event after the turn is closed" do
    post_event(request_id:, event: "finished")
    expect(response.status).to eq(200)

    post_event(request_id:, event: "status", text: "Ещё работаю")
    expect(response.status).to eq(409)
    post_event(request_id:, event: "failed", reason: "late")
    expect(response.status).to eq(409)
  end

  it "accepts events on the documented address without .json" do
    post "/wb-ask-ai-link/events",
         params: { request_id:, event: "status" }.to_json,
         headers: {
           "Api-Key" => scoped_key.key,
           "Api-Username" => admin.username,
           "Content-Type" => "application/json",
           "Accept" => "*/*",
         }

    expect(response.status).to eq(200)
  end

  it "keeps finished and stopped turns until the answer and drops a failed one" do
    stopped_question = Fabricate(:post, topic:, user: author)
    stopped_request_id = SecureRandom.uuid
    start_turn(stopped_question, stopped_request_id)
    failed_question = Fabricate(:post, topic:, user: author)
    failed_request_id = SecureRandom.uuid
    start_turn(failed_question, failed_request_id)

    post_event(request_id:, event: "finished")
    post_event(request_id: stopped_request_id, event: "stopped", reason: "user")
    post_event(request_id: failed_request_id, event: "failed", reason: "crash")

    turns = WbAskAiLink::TurnEvents.active_turns(topic.id)
    expect(turns.to_h { |turn| [turn["post_id"], turn["event"]["event"]] }).to eq(
      question.id => "finished",
      stopped_question.id => "stopped",
    )
  end

  it "accepts a late finished after the answer without bringing the turn back" do
    WbAskAiLink::TurnEvents.answered(Fabricate(:post, topic:))

    post_event(request_id:, event: "finished")
    expect(response.status).to eq(200)
    expect(WbAskAiLink::TurnEvents.active_turns(topic.id)).to be_empty
  end

  it "keeps the state of a newer turn on the same post from events of an older one" do
    newer_request_id = SecureRandom.uuid
    start_turn(question, newer_request_id)

    post_event(request_id:, event: "status", text: "Старый ход")
    expect(response.status).to eq(200)
    turn = WbAskAiLink::TurnEvents.active_turns(topic.id).sole
    expect(turn).to include("request_id" => newer_request_id)
    expect(turn["event"]).to include("event" => "started")
  end

  it "answers 404 to an unknown request and 400 to an unknown event" do
    post_event(request_id: SecureRandom.uuid, event: "status")
    expect(response.status).to eq(404)

    post_event(request_id:, event: "progress")
    expect(response.status).to eq(400)
  end

  it "refuses requests without an admin API key with the gateway scope" do
    post_event(request_id:, event: "status", key: nil)
    expect(response.status).to eq(403)

    sign_in(admin)
    post_event(request_id:, event: "status", key: nil)
    expect(response.status).to eq(403)

    read_key =
      Fabricate(
        :api_key,
        user: admin,
        api_key_scopes: [ApiKeyScope.new(resource: "topics", action: "read")],
      )
    post_event(request_id:, event: "status", key: read_key)
    expect(response.status).to eq(403)
  end

  it "refuses events when the plugin is disabled, as its key scope goes away with it" do
    SiteSetting.wb_ask_ai_link_enabled = false

    post_event(request_id:, event: "status")
    expect(response.status).to eq(403)
  end

  it "publishes events of a private message only to its participants" do
    private_topic = Fabricate(:private_message_topic, user: author)
    private_question = Fabricate(:post, topic: private_topic, user: author)
    private_request_id = SecureRandom.uuid
    start_turn(private_question, private_request_id)

    messages =
      published_events(private_topic.id) do
        post_event(request_id: private_request_id, event: "status")
      end

    expect(messages.sole.user_ids).to include(author.id)
    expect(messages.sole.user_ids).to match_array(
      private_topic.secure_audience_publish_messages[:user_ids],
    )
    expect(messages.sole.group_ids).to be_nil
  end

  it "publishes events of a restricted category only to its groups" do
    staff_category = Fabricate(:private_category, group: Group[:staff])
    staff_topic = Fabricate(:topic, category: staff_category, user: admin)
    staff_question = Fabricate(:post, topic: staff_topic, user: admin)
    staff_request_id = SecureRandom.uuid
    start_turn(staff_question, staff_request_id)

    messages =
      published_events(staff_topic.id) { post_event(request_id: staff_request_id, event: "status") }

    expect(messages.sole.group_ids).to contain_exactly(Group::AUTO_GROUPS[:staff])
  end
end
