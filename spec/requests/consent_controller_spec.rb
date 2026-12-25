# frozen_string_literal: true

RSpec.describe WbAskAiLink::ConsentController do
  fab!(:user)
  fab!(:consent_group, :group)

  before do
    SiteSetting.discourse_ai_enabled = true
    enable_current_plugin
  end

  it "reports no check when the consent group is not set and takes no consent" do
    sign_in(user)
    get "/wb-ask-ai-link/consent.json"
    expect(response.parsed_body).to eq("required" => false, "granted" => true, "version" => nil)

    post "/wb-ask-ai-link/consent.json", params: { version: "1" }
    expect(response.status).to eq(404)
  end

  it "gives and revokes consent through the consent group and the user field" do
    sign_in(user)
    SiteSetting.wb_ask_ai_link_consent_group = consent_group.id.to_s
    SiteSetting.wb_ask_ai_link_consent_version = "2026-11"

    post "/wb-ask-ai-link/consent.json", params: { version: "2026-11" }
    expect(response.parsed_body).to eq(
      "required" => true,
      "granted" => true,
      "version" => "2026-11",
      "asked" => false,
    )
    expect(consent_group.users).to include(user)
    expect(JSON.parse(user.reload.custom_fields["wb_ask_ai_link_consent"])).to include(
      "version" => "2026-11",
      "given_at" => a_kind_of(String),
    )

    delete "/wb-ask-ai-link/consent.json"
    expect(response.parsed_body).to eq("required" => true, "granted" => false, "version" => nil)
    expect(consent_group.reload.users).not_to include(user)
  end

  it "refuses a version other than the current one and an automatic consent group" do
    sign_in(user)
    SiteSetting.wb_ask_ai_link_consent_group = consent_group.id.to_s
    post "/wb-ask-ai-link/consent.json", params: { version: "2" }
    expect(response.status).to eq(400)
    expect(consent_group.users).not_to include(user)

    SiteSetting.wb_ask_ai_link_consent_group = Group::AUTO_GROUPS[:trust_level_0].to_s
    post "/wb-ask-ai-link/consent.json", params: { version: "1" }
    expect(response.status).to eq(403)
  end

  it "refuses a consent group that also stops turns or feeds the model" do
    sign_in(user)
    SiteSetting.wb_ask_ai_link_consent_group = consent_group.id.to_s
    SiteSetting.wb_ask_ai_link_stop_groups = consent_group.id.to_s

    post "/wb-ask-ai-link/consent.json", params: { version: "1" }
    expect(response.status).to eq(403)
    expect(consent_group.users).not_to include(user)
  end

  it "refuses anonymous users" do
    get "/wb-ask-ai-link/consent.json"
    expect(response.status).to eq(403)
  end

  context "with a dialog post that waits for consent" do
    fab!(:gateway_model, :vllm_model)
    fab!(:agent) do
      Fabricate(
        :ai_agent,
        default_llm: gateway_model,
        allowed_group_ids: [Group::AUTO_GROUPS[:everyone]],
      ).tap(&:ensure_user!)
    end
    fab!(:author) { Fabricate(:user, refresh_auto_groups: true) }
    fab!(:topic) { Fabricate(:topic, user: author) }
    fab!(:question) { Fabricate(:post, topic:, user: author) }

    before do
      SiteSetting.wb_ask_ai_link_agent_id = agent.id
      SiteSetting.ai_bot_allowed_groups = Group::AUTO_GROUPS[:trust_level_0].to_s
      SiteSetting.ai_bot_enabled = true
      SiteSetting.wb_ask_ai_link_consent_group = consent_group.id.to_s
      topic.upsert_custom_fields(WbAskAiLink::DIALOG_AGENT_FIELD => agent.id)
      sign_in(author)
    end

    def gateway_jobs
      Jobs::WbAskAiLinkReply.jobs.map { |job| job["args"].first["post_id"] }
    end

    it "sends the waiting post to the bot along with the consent" do
      waiting = PostCreator.create!(author, topic_id: topic.id, raw: "А что проверить дальше?")
      expect(gateway_jobs).to be_empty

      post "/wb-ask-ai-link/consent.json", params: { version: "1", post_id: waiting.id }

      expect(response.parsed_body).to include("granted" => true, "asked" => true)
      expect(gateway_jobs).to eq([waiting.id])
    end

    it "sends the first personal message to the bot along with the consent" do
      agent.update!(allow_personal_messages: true)
      waiting =
        PostCreator.create!(
          author,
          title: "Личный разговор с ботом",
          raw: "Реле не щёлкает, что проверить?",
          archetype: Archetype.private_message,
          target_usernames: agent.user.username,
        )
      expect(gateway_jobs).to be_empty

      post "/wb-ask-ai-link/consent.json", params: { version: "1", post_id: waiting.id }

      expect(response.parsed_body).to include("granted" => true, "asked" => true)
      expect(gateway_jobs).to eq([waiting.id])
      expect(Jobs::CreateAiReply.jobs).to be_empty
    end

    it "sends neither a post without a kept request nor one in another user's topic" do
      foreign_topic = Fabricate(:topic)
      foreign_topic.upsert_custom_fields(WbAskAiLink::DIALOG_AGENT_FIELD => agent.id)
      foreign = Fabricate(:post, topic: foreign_topic, user: author)
      WbAskAiLink::Consent.remember_request(foreign)
      unasked = Fabricate(:post, topic:, user: author)

      [foreign, unasked].each do |waiting|
        post "/wb-ask-ai-link/consent.json", params: { version: "1", post_id: waiting.id }
        expect(response.parsed_body).to include("granted" => true, "asked" => false)
      end
      expect(gateway_jobs).to be_empty
    end
  end
end
