# frozen_string_literal: true

module ::WbAskAiLink
  # Personal messages to the gateway agent: Discourse AI would answer them itself, without
  # the consent request and through an empty post it fills later.
  module PlaygroundPatch
    def update_playground_with(post, authorization_user: post.user)
      return super if !wb_ask_ai_link_agent? || !Reply.personal_dialog?(post.topic)

      Dialog.continue(post)
    end

    # The gateway tells a personal message from a whisper by its form, a message with a role
    # per post. A stream would leave an empty post when the link refuses the turn.
    def reply_to(post, **options, &block)
      return super if !wb_ask_ai_link_agent?
      return if !Reply.settle(post)
      return super if !post.topic.private_message?

      options = options.merge(context_style: nil, stream_reply: false)
      return super(post, **options, &block) if !Reply.personal_dialog?(post.topic)
      return if options[:existing_reply_post] && !Dialog.continues?(post)

      reply = super(post, **options, &block)
      # Discourse AI names a dialog only by an answer to its first message.
      title_playground(reply, post.user) if wb_ask_ai_link_untitled?(post, reply, options)
      reply
    end

    private

    def wb_ask_ai_link_agent?
      Dialog.gateway_agent?(bot.agent.class.id)
    end

    def wb_ask_ai_link_untitled?(post, reply, options)
      return false if reply.blank? || post.post_number == 1 || options[:existing_reply_post]

      Post.where(topic_id: post.topic_id, user_id: reply.user_id).one?
    end
  end
end
