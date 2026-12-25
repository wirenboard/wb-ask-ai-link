# frozen_string_literal: true

module ::WbAskAiLink
  # Turns the gateway turn from feature_context into X-Ask-Ai-* headers.
  module RequestHeadersProvider
    PROVIDER = ->(context) { headers_for(context) }

    # Discourse AI specs call RequestHeaders.reset!, so registration has to be repeatable.
    def self.register!
      return if DiscourseAi::RequestHeaders::PROVIDERS.include?(PROVIDER)

      DiscourseAi::RequestHeaders.register(&PROVIDER)
    end

    def self.headers_for(context)
      turn = context.feature_context.to_h[Turn::FEATURE_CONTEXT_KEY]
      return {} if turn.blank? || !SiteSetting.wb_ask_ai_link_enabled

      remember(turn)
      headers = {
        "X-Ask-Ai-Request-Id" => turn["request_id"],
        "X-Ask-Ai-Topic-Id" => turn["topic_id"].to_s,
        "X-Ask-Ai-Post-Id" => turn["post_id"].to_s,
        "X-Ask-Ai-User-Id" => turn["user_id"].to_s,
        "X-Ask-Ai-Context-Usernames" => Array(turn["context_usernames"]).join(","),
        "X-Ask-Ai-Private" => turn["private"] ? "1" : "0",
      }
      # Header values are ASCII, so the footer text goes percent-encoded.
      footer = SiteSetting.wb_ask_ai_link_reply_footer.presence
      headers["X-Ask-Ai-Reply-Footer"] = ERB::Util.url_encode(footer) if footer
      # Read here, not kept in the turn: Discourse AI logs the turn, and a name opens the file.
      attachments = moved_attachments(turn)
      headers["X-Ask-Ai-Attachments"] = attachments.join(",") if attachments.present?
      headers
    end

    # A failure here must not drop the other headers: without them the gateway sees no turn.
    def self.moved_attachments(turn)
      Turn.moved_attachments(turn)
    rescue StandardError => error
      Discourse.warn_exception(error, message: "AI agent gateway could not find the moved files")
      []
    end

    # Remembered here, not in the patch: providers run when the request is built, after the
    # quota and cancel checks. A Redis failure must not drop the headers.
    def self.remember(turn)
      TurnEvents.started(turn) if Turn.remember(turn)
    rescue StandardError => error
      Discourse.warn_exception(error, message: "AI agent gateway could not remember the turn")
    end
  end
end
