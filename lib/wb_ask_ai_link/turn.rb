# frozen_string_literal: true

module ::WbAskAiLink
  # One bot turn for the gateway: IDs, request_id and the usernames the gateway may pass on.
  module Turn
    FEATURE_CONTEXT_KEY = "wb_ask_ai_link"
    BOT_FEATURE = "bot"
    COMPRESSION_FEATURE = "context_compression"
    VLLM_PROVIDER = "vllm"
    # Discourse AI labels bot posts as "User" in topic history.
    BOT_USERNAME_LABEL = "User"
    REDIS_PREFIX = "wb_ask_ai_link:request:"
    CLOSED_PREFIX = "wb_ask_ai_link:closed:"
    MAX_ATTACHMENTS = 50

    def self.attach(llm_model, dialect, user, feature_name, feature_context)
      return feature_context if !applies?(llm_model, feature_name)
      return feature_context if feature_context.to_h.dig(FEATURE_CONTEXT_KEY, "request_id").present?

      prompt = dialect.prompt if dialect.respond_to?(:prompt)
      post = Post.includes(:topic).find_by(id: prompt&.post_id)
      return feature_context if post&.topic.blank? || user.blank?

      feature_context.to_h.deep_stringify_keys.merge(FEATURE_CONTEXT_KEY => build(post, user))
    end

    def self.applies?(llm_model, feature_name)
      feature_name.to_s == BOT_FEATURE && gateway_model?(llm_model)
    end

    def self.gateway_model?(llm_model)
      return false if !SiteSetting.wb_ask_ai_link_enabled
      return false if llm_model&.provider != VLLM_PROVIDER

      gateway_llm_id = gateway_llm_model_id
      gateway_llm_id.present? && llm_model&.id == gateway_llm_id
    end

    def self.gateway_llm_model_id
      agent = AiAgent.find_by(id: SiteSetting.wb_ask_ai_link_agent_id.presence)
      return if agent.blank?

      (agent.default_llm_id.presence || SiteSetting.ai_default_llm_model.presence)&.to_i
    end

    def self.build(post, user)
      {
        "request_id" => SecureRandom.uuid,
        "topic_id" => post.topic_id,
        "post_id" => post.id,
        "user_id" => user.id,
        "private" => post.topic.private_message? || post.whisper?,
        "context_usernames" => context_usernames(post, user),
      }
    end

    def self.context_usernames(post, user)
      topic = post.topic
      usernames = [user.username]
      if topic.custom_fields[DIALOG_AGENT_FIELD].present? && Consent.granted?(topic.user)
        usernames << topic.user.username
      end
      usernames.concat(context_group_usernames(topic))
      usernames << BOT_USERNAME_LABEL
      usernames.compact.uniq
    end

    def self.context_group_usernames(topic)
      group_ids = SiteSetting.wb_ask_ai_link_context_groups_map
      return [] if group_ids.blank?

      poster_ids = topic.posts.where(post_type: Post.types[:regular]).select(:user_id)
      User
        .where(id: poster_ids)
        .where(id: GroupUser.where(group_id: group_ids).select(:user_id))
        .pluck(:username)
    end

    # Short URL names of the files discourse-file-attachment-whisper moved from posts to staff
    # whispers. A whisper does not name the post, so the owner of the file decides.
    def self.moved_attachments(turn)
      usernames = Array(turn["context_usernames"]) - [BOT_USERNAME_LABEL]
      owners = User.where(username: usernames).select(:id)
      whispers =
        Post.where(
          topic_id: turn["topic_id"],
          user_id: Discourse::SYSTEM_USER_ID,
          post_type: Post.types[:whisper],
        )
      # The same file from another user is the same upload, noted only in user_uploads.
      Upload
        .where(user_id: owners)
        .or(Upload.where(id: UserUpload.where(user_id: owners).select(:upload_id)))
        .joins(:upload_references)
        .where(upload_references: { target_type: "Post", target_id: whispers.select(:id) })
        .order("upload_references.target_id DESC, upload_references.id DESC")
        .map { |upload| File.basename(upload.short_path) }
        .uniq
        .first(MAX_ATTACHMENTS)
        .reverse
    end

    # A turn of a user without consent, or of a reply whose ask a stop replaced meanwhile.
    def self.refused?(turn_context, user)
      !Consent.granted?(user) || !Reply.run_current?(turn_context[FEATURE_CONTEXT_KEY]["post_id"])
    end

    # Returns true only for the first call with this request_id.
    def self.remember(turn)
      Discourse.redis.set(
        "#{REDIS_PREFIX}#{turn["request_id"]}",
        turn.slice("topic_id", "post_id", "user_id").to_json,
        ex: ttl,
        nx: true,
      )
    end

    def self.recall(request_id)
      remembered = Discourse.redis.get("#{REDIS_PREFIX}#{request_id}")
      JSON.parse(remembered).merge("request_id" => request_id) if remembered
    end

    # Returns true only for the first call: later events for the turn get 409.
    def self.close(request_id)
      Discourse.redis.set("#{CLOSED_PREFIX}#{request_id}", "1", ex: ttl, nx: true)
    end

    def self.reopen(request_id)
      Discourse.redis.del("#{CLOSED_PREFIX}#{request_id}")
    end

    def self.closed?(request_id)
      Discourse.redis.exists?("#{CLOSED_PREFIX}#{request_id}")
    end

    def self.ttl
      SiteSetting.wb_ask_ai_link_request_ttl_minutes.minutes.to_i
    end
  end
end
