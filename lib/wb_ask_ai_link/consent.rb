# frozen_string_literal: true

module ::WbAskAiLink
  # Consent check, switched on by wb_ask_ai_link_consent_group: membership with the current text
  # version is the consent.
  module Consent
    FIELD = "wb_ask_ai_link_consent"
    REQUEST_PREFIX = "wb_ask_ai_link:consent_request:"

    def self.required?
      SiteSetting.wb_ask_ai_link_consent_group.present?
    end

    # A consent to an older version of the text does not count.
    def self.granted?(user)
      return false if user.blank?
      return true if !required?

      GroupUser.exists?(group_id: SiteSetting.wb_ask_ai_link_consent_group, user_id: user.id) &&
        given_version(user) == SiteSetting.wb_ask_ai_link_consent_version
    end

    def self.given_version(user)
      stored = user.custom_fields[FIELD]
      JSON.parse(stored)["version"] if stored.present?
    end

    def self.state(user)
      { required: required?, granted: granted?(user), version: given_version(user) }
    end

    def self.give!(user)
      consent_group.add(user)
      user.upsert_custom_fields(
        FIELD => {
          "version" => SiteSetting.wb_ask_ai_link_consent_version,
          "given_at" => Time.zone.now.iso8601,
        }.to_json,
      )
      Discourse.redis.del(request_key(user.id))
    end

    def self.revoke!(user)
      consent_group.remove(user)
      UserCustomField.where(user_id: user.id, name: FIELD).delete_all
      user.clear_custom_fields
    end

    # Anyone may join it, so it must be a manual group that grants nothing else the plugin checks.
    def self.consent_group
      group = Group.find_by(id: SiteSetting.wb_ask_ai_link_consent_group)
      raise Discourse::InvalidAccess if group.blank? || group.automatic?

      privileged_ids =
        SiteSetting.wb_ask_ai_link_stop_groups_map + SiteSetting.wb_ask_ai_link_context_groups_map
      raise Discourse::InvalidAccess if privileged_ids.include?(group.id)

      group
    end

    # Discourse AI keeps silent on such a call, so the author is asked for consent instead.
    def self.check_call(post)
      return if !required? || post.topic.blank?

      bot_user_id = Reply.agent&.user_id
      return if bot_user_id.blank? || post.user_id == bot_user_id || granted?(post.user)

      if Reply.personal_dialog?(post.topic)
        # Dialog asks there, but gets no message from an author outside the access groups.
        return if Reply.groups_allowed?(post.user) || !Dialog.continues?(post)
      elsif !called?(post, bot_user_id)
        return
      end

      TurnEvents.consent_required(post)
    end

    # Kept for the topic JSON as long as a turn: the author may open the topic after the message.
    def self.remember_request(post)
      key = request_key(post.user_id)
      Discourse.redis.hset(key, post.topic_id.to_s, post.id.to_s)
      Discourse.redis.expire(key, Turn.ttl)
    end

    def self.requested_post_id(topic_id, user)
      Discourse.redis.hget(request_key(user.id), topic_id.to_s)&.to_i
    end

    # The author's post in their own topic whose request for this consent is still kept.
    def self.waiting_post(post_id, user)
      post = Post.includes(:topic).find_by(id: post_id) if post_id.present?
      return if post&.topic.blank? || post.user_id != user.id || post.topic.user_id != user.id

      post if requested_post_id(post.topic_id, user) == post.id
    end

    def self.request_key(user_id)
      "#{REQUEST_PREFIX}#{user_id}"
    end

    # The same call as Discourse AI sees it: a mention or a reply to the bot.
    def self.called?(post, bot_user_id)
      return true if post.reply_to_post_number && post.reply_to_post&.user_id == bot_user_id

      bot_username = User.where(id: bot_user_id).pick(:username_lower)
      post.mentions.map(&:downcase).include?(bot_username)
    end
  end
end
