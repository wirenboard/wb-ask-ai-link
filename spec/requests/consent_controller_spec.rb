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
end
