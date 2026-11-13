# frozen_string_literal: true

module ::WbAskAiLink
  # The asker's comment on a gateway answer; staff read it through Data Explorer.
  module Feedback
    COMMENT_FIELD = "wb_ask_ai_link_feedback"
    MAX_LENGTH = 1000
    PER_MINUTE = 10

    # Only the topic author, as the rating block in the interface.
    def self.allowed?(post, user)
      user.present? && post.topic&.user_id == user.id &&
        TurnEvents.gateway_reply?(post.custom_fields)
    end

    def self.save!(post, user, comment)
      payload = {
        "user_id" => user.id,
        "comment" => comment,
        "created_at" => Time.zone.now.iso8601,
      }
      post.upsert_custom_fields(COMMENT_FIELD => payload.to_json)
    end
  end
end
