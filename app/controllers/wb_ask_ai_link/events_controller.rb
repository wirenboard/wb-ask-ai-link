# frozen_string_literal: true

module ::WbAskAiLink
  # Accepts turn events from the gateway, authenticated by an admin API key.
  class EventsController < ::ApplicationController
    requires_plugin PLUGIN_NAME
    requires_login

    def create
      raise Discourse::InvalidAccess if !is_api?

      event = params.require(:event)
      fields = TurnEvents::GATEWAY_FIELDS[event]
      raise Discourse::InvalidParameters.new(:event) if fields.nil?

      request = Turn.recall(params.require(:request_id))
      raise Discourse::NotFound if request.blank?

      event_fields = params.slice(:ts, *fields).permit(:ts, *fields).to_h
      if TurnEvents.from_gateway(request, event, event_fields)
        render json: success_json
      else
        render json: failed_json, status: :conflict
      end
    end
  end
end
