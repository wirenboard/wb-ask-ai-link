# frozen_string_literal: true

module ::WbAskAiLink
  # Consent check, switched on by wb_ask_ai_link_consent_group: membership is the consent.
  module Consent
    FIELD = "wb_ask_ai_link_consent"
    VERSION_MAX_LENGTH = 100

    def self.required?
      SiteSetting.wb_ask_ai_link_consent_group.present?
    end

    def self.granted?(user)
      return false if user.blank?

      !required? ||
        GroupUser.exists?(group_id: SiteSetting.wb_ask_ai_link_consent_group, user_id: user.id)
    end

    def self.state(user)
      stored = user.custom_fields[FIELD]
      {
        required: required?,
        granted: granted?(user),
        version: stored.present? ? JSON.parse(stored)["version"] : nil,
      }
    end

    def self.give!(user, version)
      consent_group.add(user)
      user.upsert_custom_fields(
        FIELD => { "version" => version, "given_at" => Time.zone.now.iso8601 }.to_json,
      )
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
      return if !required?

      bot_user_id = Reply.agent&.user_id
      return if bot_user_id.blank? || post.user_id == bot_user_id
      return if !called?(post, bot_user_id) || granted?(post.user)

      TurnEvents.consent_required(post)
    end

    # The same call as Discourse AI sees it: a mention or a reply to the bot.
    def self.called?(post, bot_user_id)
      return true if post.reply_to_post_number && post.reply_to_post&.user_id == bot_user_id

      bot_username = User.where(id: bot_user_id).pick(:username_lower)
      post.mentions.map(&:downcase).include?(bot_username)
    end
  end
end
