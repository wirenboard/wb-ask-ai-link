# frozen_string_literal: true

module ::WbAskAiLink
  # Turn events: published to the topic channel and kept as the topic's active turns.
  module TurnEvents
    CHANNEL_PREFIX = "/wb-ask-ai-link/topic/"
    STATE_PREFIX = "wb_ask_ai_link:topic:"
    LOCK_PREFIX = "wb_ask_ai_link:topic_lock:"
    GATEWAY_FIELDS = {
      "accepted" => %w[started_at],
      "rejected" => %w[reason],
      "status" => %w[text step],
      "warning" => %w[text steps_left],
      "finished" => [],
      "stopped" => %w[reason],
      "failed" => %w[reason error_id],
    }.freeze
    # The gateway sends nothing for the turn after these.
    CLOSING_EVENTS = %w[rejected finished stopped failed].freeze
    # No answer post follows these; after finished and stopped the post may still come.
    ENDING_EVENTS = %w[rejected failed answered].freeze
    # Without a request_id a stop comes from the plugin itself, before the gateway.
    UNANSWERED_EVENTS = %w[rejected failed stopped].freeze

    def self.channel(topic_id)
      "#{CHANNEL_PREFIX}#{topic_id}"
    end

    def self.queued(post)
      payload = { "event" => "queued", "post_id" => post.id, "user_id" => post.user_id }
      emit(payload.merge("queued_at" => Time.zone.now.iso8601(6)), start: true)
    end

    def self.started(turn)
      emit(
        turn_payload("started", turn).merge("started_at" => Time.zone.now.iso8601(6)),
        start: true,
      )
    end

    # Events the plugin publishes for a turn that has not reached the gateway.
    def self.own_event(post, event, fields = {})
      emit({ "event" => event, "post_id" => post.id, "user_id" => post.user_id }.merge(fields))
    end

    # Only to the author: the rest of the topic sees no call.
    def self.consent_required(post)
      Consent.remember_request(post)
      payload = { "event" => "consent_required", "post_id" => post.id, "user_id" => post.user_id }
      MessageBus.publish(channel(post.topic_id), payload, user_ids: [post.user_id])
    end

    def self.failed(turn, error)
      return if !Turn.close(turn["request_id"])

      emit(turn_payload("failed", turn).merge("reason" => failure_reason(error)))
    rescue StandardError => publish_error
      Discourse.warn_exception(publish_error, message: "AI agent gateway could not publish failed")
    end

    # Returns false when the turn is already closed.
    def self.from_gateway(request, event, fields)
      request_id = request["request_id"]
      closing = CLOSING_EVENTS.include?(event)
      if closing
        return false if !Turn.close(request_id)
      elsif Turn.closed?(request_id)
        return false
      end

      begin
        emit(turn_payload(event, request).merge(fields))
      rescue StandardError
        Turn.reopen(request_id) if closing
        raise
      end
      true
    end

    # In private messages the bot first creates an empty post and fills it by an edit.
    def self.reply_created(post, opts)
      answered(post) if post.raw.present? && gateway_reply?(opts.to_h[:custom_fields])
    end

    # Retry and private messages land the answer by a bot edit; bot users have negative IDs.
    def self.reply_edited(post)
      return if !post.user_id.to_i.negative? || !post.last_editor_id.to_i.negative?

      answered(post) if gateway_reply?(post.custom_fields)
    end

    # Bot replies in a topic are serialized by Discourse AI, so the reply belongs to the latest turn.
    def self.answered(post)
      turn =
        active_turns(post.topic_id)
          .select { |record| record["request_id"].present? }
          .max_by { |record| record["started_at"].to_s }
      return if turn.blank?

      payload =
        turn_payload("answered", turn).merge(
          "reply_post_id" => post.id,
          "reply_post_number" => post.post_number,
        )
      emit(payload)
    end

    def self.active_turns(topic_id)
      fresh_after = Turn.ttl.seconds.ago.to_i
      Discourse
        .redis
        .hvals("#{STATE_PREFIX}#{topic_id}")
        .filter_map do |stored|
          record = JSON.parse(stored)
          record.except("updated_at") if record["updated_at"].to_i > fresh_after
        end
    end

    def self.turn_for(post)
      active_turns(post.topic_id).find { |turn| turn["post_id"] == post.id }
    end

    def self.queued?(post)
      turn = turn_for(post)
      turn.present? && turn["request_id"].blank? && turn.dig("event", "event") == "queued"
    end

    # Turns on hidden posts, like whispers, are shown as the post itself: to staff and its author.
    def self.visible_turns(topic_id, guardian)
      active_turns(topic_id).select do |turn|
        !turn["hidden"] || guardian.is_staff? || turn["user_id"] == guardian.user&.id
      end
    end

    # Published under the topic lock, so the channel order matches the state. Returns false
    # for an event of a turn the post no longer has.
    def self.emit(payload, start: false)
      question = Post.includes(:topic).find_by(id: payload["post_id"])
      return false if question&.topic.blank?

      DistributedMutex.synchronize("#{LOCK_PREFIX}#{question.topic_id}") do
        next false if !track(question, payload, start)

        question.publish_message!(channel(question.topic_id), payload)
        true
      end
    end

    # A start creates the post's record; other events only update the record of their turn.
    def self.track(question, payload, start)
      key = "#{STATE_PREFIX}#{question.topic_id}"
      field = question.id.to_s
      stored = Discourse.redis.hget(key, field)
      record = stored && JSON.parse(stored)
      if start
        record = {} if record.nil? || record["request_id"].present?
        record.merge!(payload.slice("queued_at", "started_at"))
      else
        return true if record.nil?
        if record["request_id"].present? && record["request_id"] != payload["request_id"]
          return false
        end
      end

      event = payload["event"]
      if ENDING_EVENTS.include?(event) || (event == "stopped" && payload["request_id"].blank?)
        Discourse.redis.hdel(key, field)
        Discourse.redis.del(Reply.lock_key(question.id)) if UNANSWERED_EVENTS.include?(event)
      else
        record.merge!(
          payload.slice("post_id", "user_id", "request_id"),
          "event" => payload,
          "hidden" => Topic.visible_post_types.exclude?(question.post_type),
          "updated_at" => Time.zone.now.to_i,
        )
        Discourse.redis.hset(key, field, record.to_json)
        Discourse.redis.expire(key, Turn.ttl)
      end
      true
    end

    def self.turn_payload(event, source)
      { "event" => event }.merge(source.slice("request_id", "post_id", "user_id"))
    end

    def self.failure_reason(error)
      case error
      when LlmQuotaUsage::QuotaExceededError, LlmCreditAllocation::CreditLimitExceeded
        "quota"
      when DiscourseAi::Completions::Endpoints::Base::CompletionFailed
        "gateway_unavailable"
      else
        "error"
      end
    end

    def self.gateway_reply?(custom_fields)
      return false if !SiteSetting.wb_ask_ai_link_enabled

      agent_id = custom_fields.to_h[DiscourseAi::AiBot::POST_AI_AGENT_ID_FIELD]
      agent_id.present? && agent_id.to_s == SiteSetting.wb_ask_ai_link_agent_id.to_s
    end
  end
end
