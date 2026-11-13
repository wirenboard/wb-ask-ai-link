# frozen_string_literal: true

RSpec.describe WbAskAiLink::EnabledValidator do
  subject(:validator) { described_class.new }

  it "allows turning the plugin off" do
    expect(validator.valid_value?("f")).to eq(true)
  end

  it "rejects turning the plugin on while Discourse AI is disabled" do
    SiteSetting.discourse_ai_enabled = false
    expect(validator.valid_value?("t")).to eq(false)
  end

  it "allows turning the plugin on when Discourse AI is enabled" do
    SiteSetting.discourse_ai_enabled = true
    expect(validator.valid_value?("t")).to eq(true)
  end
end
