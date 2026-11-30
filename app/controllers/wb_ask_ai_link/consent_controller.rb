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

      # Read before the consent, which drops the request.
      waiting = Consent.waiting_post(params[:post_id], current_user)
      Consent.give!(current_user)
      # The client repeats the button itself; a dialog post that waited goes to the bot from here.
      asked = waiting.present? && Dialog.continue(waiting).in?(%i[queued already])
      render json: Consent.state(current_user).merge(asked:)
    end

    def destroy
      raise Discourse::NotFound if !Consent.required?

      Consent.revoke!(current_user)
      render json: Consent.state(current_user)
    end
  end
end
