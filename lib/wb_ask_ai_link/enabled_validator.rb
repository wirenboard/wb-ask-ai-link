# frozen_string_literal: true

module ::WbAskAiLink
  class EnabledValidator
    def initialize(opts = {})
      @opts = opts
    end

    def valid_value?(val)
      val == "f" || SiteSetting.discourse_ai_enabled
    end

    def error_message
      I18n.t("wb_ask_ai_link.errors.discourse_ai_disabled")
    end
  end
end
