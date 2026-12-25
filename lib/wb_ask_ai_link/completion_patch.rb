# frozen_string_literal: true

module ::WbAskAiLink
  # Attaches the gateway turn to feature_context, drops a turn the link refuses and reports
  # the turn as failed when the request fails.
  module CompletionPatch
    def perform_completion!(
      dialect,
      user,
      model_params = {},
      feature_name: nil,
      feature_context: nil,
      **kwargs,
      &blk
    )
      # The gateway has no summary to give, and Discourse AI would put its reply in place of the
      # history. Without a summary it keeps the history or drops the oldest messages.
      return if feature_name.to_s == Turn::COMPRESSION_FEATURE && Turn.gateway_model?(llm_model)

      turn_context = Turn.attach(llm_model, dialect, user, feature_name, feature_context)
      if !turn_context.equal?(feature_context) && Turn.refused?(turn_context, user)
        # Cancelled as Discourse AI cancels a reply: no request and no reply post.
        kwargs[:cancel_manager]&.cancel!
        return
      end

      begin
        super(
          dialect,
          user,
          model_params,
          feature_name:,
          feature_context: turn_context,
          **kwargs,
          &blk
        )
      rescue StandardError => error
        if !turn_context.equal?(feature_context)
          TurnEvents.failed(turn_context[Turn::FEATURE_CONTEXT_KEY], error)
        end
        raise
      end
    end
  end
end
