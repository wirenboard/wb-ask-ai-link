# frozen_string_literal: true

module ::WbAskAiLink
  # The topic author's dialog with the bot: marked on the first call, continued without a call.
  module Dialog
    # A post created past validations is not the author writing now: a topic merge recreates
    # an old first post this way.
    def self.post_created(post, opts)
      topic = post.topic
      return if topic.blank? || post.user_id != topic.user_id || opts.to_h[:skip_validations]
      return if post.post_type != Post.types[:regular]

      agent = Reply.agent
      return if agent&.user_id.blank?

      if discourse_ai_call?(post, agent)
        mark(topic) if Consent.called?(post, agent.user_id) && Reply.allowed?(post, post.user)
      else
        continue(post)
      end
    end

    # Discourse AI answers a call to any of its bots itself, to the gateway bot only while the
    # agent allows topic mentions.
    def self.discourse_ai_call?(post, agent)
      called_ids = called_user_ids(post)
      return false if called_ids.empty?

      called_ids &=
        AiAgent.where.not(user_id: nil).pluck(:user_id) |
          LlmModel.where.not(user_id: nil).pluck(:user_id)
      called_ids.delete(agent.user_id) if !agent.allow_topic_mentions
      called_ids.any?
    end

    def self.called_user_ids(post)
      mentions = post.mentions.map(&:downcase)
      called_ids = mentions.empty? ? [] : User.where(username_lower: mentions).pluck(:id)
      called_ids << post.reply_to_post.user_id if post.reply_to_post_number && post.reply_to_post
      called_ids
    end

    def self.continue(post)
      return if !continues?(post)
      return TurnEvents.consent_required(post) if !Consent.granted?(post.user)

      Reply.ask(post, continuation: true) if Reply.groups_allowed?(post.user)
    end

    # The dialog part of the checks; the reply job repeats it before the reply.
    def self.continues?(post)
      topic = post.topic
      return false if !SiteSetting.wb_ask_ai_link_continue_dialog
      return false if topic.custom_fields[DIALOG_AGENT_FIELD].blank? || solved?(topic)
      return false if engineer_joined?(topic)

      Reply.place_allowed?(post, post.user)
    end

    # An engineer from wb_ask_ai_link_context_groups wrote a regular post; bots have negative IDs.
    def self.engineer_joined?(topic)
      group_ids = SiteSetting.wb_ask_ai_link_context_groups_map
      return false if group_ids.empty?

      Post
        .where(topic_id: topic.id, post_type: Post.types[:regular])
        .where("posts.user_id > 0")
        .where.not(user_id: topic.user_id)
        .where(user_id: GroupUser.where(group_id: group_ids).select(:user_id))
        .exists?
    end

    def self.mark(topic)
      return if topic.custom_fields[DIALOG_AGENT_FIELD].present?

      topic.upsert_custom_fields(DIALOG_AGENT_FIELD => Reply.agent.id)
    end

    def self.solved?(topic)
      topic.respond_to?(:solved) && topic.solved.present?
    end
  end
end
