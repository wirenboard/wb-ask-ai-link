# frozen_string_literal: true

RSpec.describe WbAskAiLink::TurnEvents do
  fab!(:admin)
  fab!(:author, :user)
  fab!(:topic) { Fabricate(:topic, user: author) }
  fab!(:question) { Fabricate(:post, topic:, user: author) }

  before do
    SiteSetting.discourse_ai_enabled = true
    enable_current_plugin
  end

  def start_turn(post)
    turn = { "request_id" => SecureRandom.uuid, "topic_id" => post.topic_id, "post_id" => post.id }
    turn["user_id"] = post.user_id
    WbAskAiLink::Turn.remember(turn)
    described_class.started(turn)
    turn
  end

  def published(&block)
    MessageBus.track_publish(described_class.channel(topic.id), &block)
  end

  it "shows turns on a whisper only to staff and its author" do
    SiteSetting.whispers_allowed_groups = Group::AUTO_GROUPS[:staff].to_s
    whisper = Fabricate(:post, topic:, user: admin, post_type: Post.types[:whisper])

    messages = published { start_turn(whisper) }
    start_turn(question)

    expect(messages.sole.user_ids).to include(admin.id)
    expect(messages.sole.user_ids).not_to include(author.id)
    expect(
      described_class.visible_turns(topic.id, Guardian.new).map { |turn| turn["post_id"] },
    ).to eq([question.id])
    expect(described_class.visible_turns(topic.id, admin.guardian).size).to eq(2)
  end

  it "counts a reply as the gateway's by the gateway agent's model, only a vLLM one" do
    gateway_model = Fabricate(:vllm_model)
    SiteSetting.wb_ask_ai_link_agent_id = Fabricate(:ai_agent, default_llm: gateway_model).id
    fields = { DiscourseAi::AiBot::POST_AI_LLM_MODEL_ID_FIELD => gateway_model.id }
    expect(described_class.gateway_reply?(fields)).to eq(true)
    expect(described_class.gateway_reply?(fields.transform_values(&:to_s))).to eq(true)

    gateway_model.update!(provider: "open_ai")
    expect(described_class.gateway_reply?(fields)).to eq(false)
  end

  it "keeps a stopped turn until its partial answer is posted" do
    turn = start_turn(question)
    described_class.from_gateway(turn, "stopped", { "reason" => "user" })

    messages = published { described_class.answered(Fabricate(:post, topic:)) }

    expect(messages.sole.data).to include("event" => "answered", "request_id" => turn["request_id"])
    expect(described_class.active_turns(topic.id)).to be_empty
  end

  it "publishes no own stop once the turn has reached the gateway" do
    start_turn(question)

    messages = published { expect(described_class.own_event(question, "stopped")).to eq(false) }

    expect(messages).to be_empty
    expect(described_class.turn_for(question)["event"]).to include("event" => "started")
  end

  it "leaves a closing event that failed to publish open for the gateway retry" do
    turn = start_turn(question)
    allow(MessageBus).to receive(:publish).and_raise(Redis::CannotConnectError)

    expect { described_class.from_gateway(turn, "finished", {}) }.to raise_error(
      Redis::CannotConnectError,
    )

    allow(MessageBus).to receive(:publish).and_call_original
    expect(described_class.from_gateway(turn, "finished", {})).to eq(true)
  end
end
