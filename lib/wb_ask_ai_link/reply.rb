# frozen_string_literal: true

module ::WbAskAiLink
  # The button: one reply per post, run by the plugin's own job through reply_to_post.
  module Reply
    LOCK_PREFIX = "wb_ask_ai_link:post:"
    REPLY_LOCK_PREFIX = "discourse_ai:reply:topic:"
    STOP_TIMEOUT = 5
    STOPS_PER_MINUTE = 10
    SETTLE_SECONDS = 5
    RUN_VARIABLE = :wb_ask_ai_link_run

    def self.agent
      AiAgent.find_by(id: SiteSetting.wb_ask_ai_link_agent_id.presence, enabled: true)
    end

    # Returns nil when the button may run, else the error key; consent goes before the groups,
    # which may include the consent group.
    def self.button_error(post, user)
      return "cannot_ask" if post&.post_number != 1 || post.topic&.user_id != user&.id
      return "cannot_ask" if !place_allowed?(post, user) || answered?(post.topic)
      return "consent_required" if !Consent.granted?(user)

      "cannot_ask" if !groups_allowed?(user)
    end

    def self.allowed?(post, user)
      place_allowed?(post, user) && Consent.granted?(user) && groups_allowed?(user)
    end

    # What Discourse AI checks on a mention but not on reply_to_post.
    def self.place_allowed?(post, user)
      topic = post&.topic
      return false if topic.blank? || user.blank?
      return false if !SiteSetting.discourse_ai_enabled || !SiteSetting.ai_bot_enabled
      return false if topic.closed? || topic.archived?
      return false if topic.private_message? && !personal_dialog?(topic)
      return false if post.hidden? || post.post_type != Post.types[:regular]
      return false if !user.guardian.can_see?(post)
      return false if !user.guardian.can_create_post_on_topic?(topic)

      LlmModel.find_by(id: Turn.gateway_llm_model_id)&.provider == Turn::VLLM_PROVIDER
    end

    # Discourse AI marks a dialog opened with its bot; other personal messages are left to it.
    def self.personal_dialog?(topic)
      return false if !topic.private_message?
      return false if topic.custom_fields[DiscourseAi::AiBot::TOPIC_AI_BOT_PM_FIELD].blank?

      bot_agent = agent
      return false if !bot_agent&.allow_personal_messages

      topic.topic_allowed_users.exists?(user_id: bot_agent.user_id)
    end

    # Both Discourse AI locks: the agent groups and ai_bot_allowed_groups.
    def self.groups_allowed?(user)
      return false if !user.in_any_groups?(SiteSetting.ai_bot_allowed_groups_map)

      agent_id = agent&.id
      agent_id.present? && DiscourseAi::Agents::Agent.find_by(id: agent_id, user:).present?
    end

    def self.answered?(topic)
      bot_user_id = agent&.user_id
      bot_user_id.present? && Post.where(topic_id: topic.id, user_id: bot_user_id).exists?
    end

    def self.can_stop?(post, user)
      return false if post.blank? || user.blank? || !user.guardian.can_see?(post)

      post.user_id == user.id || user.in_any_groups?(SiteSetting.wb_ask_ai_link_stop_groups_map)
    end

    # Returns :queued, or :already when the post has a turn or its reply lock is taken.
    def self.ask(post, continuation: false)
      return :already if TurnEvents.turn_for(post).present?

      token = SecureRandom.hex(16)
      return :already if !Discourse.redis.set(lock_key(post.id), token, ex: Turn.ttl, nx: true)

      begin
        Dialog.mark(post.topic)
        TurnEvents.queued(post)
        Jobs.enqueue(:wb_ask_ai_link_reply, post_id: post.id, token:, continuation:)
      rescue StandardError
        abandon(post, "error")
        Discourse.redis.del(lock_key(post.id)) if current?(post.id, token)
        raise
      end
      :queued
    end

    # A stop or a new ask replaces the token. It is checked under the topic reply lock and again
    # right before the request, so a stop while the job waits or builds the context is honoured.
    def self.run(post_id, token, continuation: false)
      post = Post.includes(:topic).find_by(id: post_id)
      return if post.blank?

      in_turn(post.topic_id) do
        next if !current?(post.id, token)
        next abandon(post, "not_allowed") if !allowed?(post, post.user)
        next abandon(post, "not_allowed") if continuation && !Dialog.continues?(post)

        begin
          Thread.current.thread_variable_set(RUN_VARIABLE, [post.id, token])
          # Discourse AI sets a title only for a personal message, by the answer to its first post.
          DiscourseAi::AiBot::Playground.reply_to_post(
            post:,
            agent_id: agent.id,
            auto_set_title: true,
          )
        ensure
          Thread.current.thread_variable_set(RUN_VARIABLE, nil)
          abandon(post, "error") if current?(post.id, token) && TurnEvents.queued?(post)
        end
      end
    end

    # Discourse AI takes this lock around every reply in a topic; it is reentrant within a thread.
    def self.in_turn(topic_id, &)
      DiscourseAi::AiBot::ReplyLock.synchronize("#{REPLY_LOCK_PREFIX}#{topic_id}", &)
    end

    # Waits while other plugins rewrite a new post: Discourse AI adds an error to the answer when
    # the post changed meanwhile. Returns false when the post is deleted.
    def self.settle(post)
      left = SETTLE_SECONDS - (Time.zone.now - post.created_at)
      sleep(left) if left > 0
      # An older post may have changed too: it was read before the reply waited for its turn.
      post.reload
      !post.trashed? && !post.user_deleted? && post.topic.present?
    end

    # Returns :stopped for a queued turn, :forwarded, :failed or nil when nothing runs.
    def self.stop(post)
      turn = TurnEvents.turn_for(post)
      return if turn.blank? || %w[finished stopped].include?(turn.dig("event", "event"))
      return :stopped if turn["request_id"].blank? && TurnEvents.own_event(post, "stopped")

      request_id = turn["request_id"] || TurnEvents.turn_for(post)&.dig("request_id")
      return if request_id.blank?

      forward_stop(request_id) ? :forwarded : :failed
    end

    # The gateway checks the same key Discourse AI sends with every request.
    def self.forward_stop(request_id)
      base_url = SiteSetting.wb_ask_ai_link_gateway_url.presence
      model = LlmModel.find_by(id: Turn.gateway_llm_model_id)
      return false if base_url.blank? || model.blank?

      uri = URI.join("#{base_url.chomp("/")}/", "v1/requests/#{CGI.escape(request_id)}/stop")
      # The model key goes only to the host it is meant for.
      return false if uri.host != URI(model.url).host

      FinalDestination::HTTP.start(
        uri.host,
        uri.port,
        use_ssl: uri.scheme == "https",
        open_timeout: STOP_TIMEOUT,
        read_timeout: STOP_TIMEOUT,
        write_timeout: STOP_TIMEOUT,
      ) do |http|
        request = Net::HTTP::Post.new(uri.request_uri)
        request["Authorization"] = "Bearer #{model.api_key}"
        http.request(request).is_a?(Net::HTTPSuccess)
      end
    rescue StandardError => error
      Discourse.warn_exception(error, message: "AI agent gateway could not forward stop")
      false
    end

    # The turn never reached the gateway; failed also frees the post for another ask.
    def self.abandon(post, reason)
      TurnEvents.own_event(post, "failed", "reason" => reason)
    rescue StandardError => error
      Discourse.warn_exception(error, message: "AI agent gateway could not report a lost turn")
    end

    def self.current?(post_id, token)
      Discourse.redis.get(lock_key(post_id)) == token
    end

    # False only while this thread runs a reply to the post whose token a stop or an ask replaced.
    def self.run_current?(post_id)
      run_post_id, token = Thread.current.thread_variable_get(RUN_VARIABLE)
      run_post_id != post_id || current?(post_id, token)
    end

    def self.lock_key(post_id)
      "#{LOCK_PREFIX}#{post_id}"
    end
  end
end
