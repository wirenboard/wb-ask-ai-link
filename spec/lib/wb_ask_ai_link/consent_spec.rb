# frozen_string_literal: true

RSpec.describe WbAskAiLink::Consent do
  fab!(:gateway_model, :vllm_model)
  fab!(:agent) { Fabricate(:ai_agent, default_llm: gateway_model).tap(&:ensure_user!) }
  fab!(:author, :user)
  fab!(:topic) { Fabricate(:topic, user: author) }
  fab!(:consent_group, :group)

  before do
    SiteSetting.discourse_ai_enabled = true
    enable_current_plugin
    SiteSetting.wb_ask_ai_link_agent_id = agent.id
    SiteSetting.wb_ask_ai_link_consent_group = consent_group.id.to_s
  end

  def call_events(raw: "@#{agent.user.username} помоги", **attributes)
    MessageBus.track_publish(WbAskAiLink::TurnEvents.channel(topic.id)) do
      PostCreator.create!(author, topic_id: topic.id, raw:, **attributes)
    end
  end

  it "asks only the author for consent when they call the bot without it" do
    messages = call_events

    expect(messages.sole.data).to include("event" => "consent_required", "user_id" => author.id)
    expect(messages.sole.user_ids).to eq([author.id])
  end

  it "treats a reply to the bot as a call, as Discourse AI does" do
    bot_post = Fabricate(:post, topic:, user: agent.user)

    messages = call_events(raw: "А что дальше?", reply_to_post_number: bot_post.post_number)

    expect(messages.sole.data["event"]).to eq("consent_required")
  end

  it "counts only a consent to the current version of the text" do
    described_class.give!(author)
    SiteSetting.wb_ask_ai_link_consent_version = "2"

    expect(described_class.granted?(author)).to eq(false)
    expect(call_events.sole.data["event"]).to eq("consent_required")

    described_class.give!(author)
    expect(described_class.state(author)).to eq(required: true, granted: true, version: "2")
  end

  it "stays silent for consented authors, posts without a call and a switched off check" do
    expect(call_events(raw: "Просто вопрос без бота")).to be_empty

    described_class.give!(author)
    expect(call_events).to be_empty

    described_class.revoke!(author)
    SiteSetting.wb_ask_ai_link_consent_group = ""
    expect(call_events).to be_empty
  end
end
