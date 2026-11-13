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

      version = params.require(:version).to_s
      if version.length > Consent::VERSION_MAX_LENGTH
        raise Discourse::InvalidParameters.new(:version)
      end

      Consent.give!(current_user, version)
      render json: Consent.state(current_user)
    end

    def destroy
      raise Discourse::NotFound if !Consent.required?

      Consent.revoke!(current_user)
      render json: Consent.state(current_user)
    end
  end
end
