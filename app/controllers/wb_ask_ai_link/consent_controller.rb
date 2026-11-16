# frozen_string_literal: true

module ::WbAskAiLink
  # Consent of the current user: state, give and revoke.
  class ConsentController < ::ApplicationController
    requires_plugin PLUGIN_NAME
    requires_login

    def show
      render json: Consent.state(current_user)
    end

    def create
      raise Discourse::NotFound if !Consent.required?

      # The version of the text the user saw: the admin may have changed it since.
      if params.require(:version).to_s != SiteSetting.wb_ask_ai_link_consent_version
        raise Discourse::InvalidParameters.new(:version)
      end

      Consent.give!(current_user)
      render json: Consent.state(current_user)
    end

    def destroy
      raise Discourse::NotFound if !Consent.required?

      Consent.revoke!(current_user)
      render json: Consent.state(current_user)
    end
  end
end
