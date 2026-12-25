# frozen_string_literal: true

module ::WbAskAiLink
  # Personal messages to the gateway agent: Discourse AI would answer them itself, without
  # the consent request and through an empty post it fills later.
  module PlaygroundPatch
    def update_playground_with(post, authorization_user: post.user)
      return super if !wb_ask_ai_link_agent? || !Reply.personal_dialog?(post.topic)

      Dialog.continue(post)
    end

    # The gateway knows a personal dialog by its form, a message with a role per post. A stream
    # would leave an empty post when the link refuses the turn.
    def reply_to(post, **options, &block)
      return super if !wb_ask_ai_link_agent?

      # The post may be deleted while the reply waits for its turn, so the checks come after it.
      Reply.in_turn(post.topic_id) do
        # On a retry Discourse AI may name the user who pressed the button, not the author.
        next if !Reply.settle(post) || !Consent.granted?(post.user)
        next super(post, **options, &block) if !post.topic.private_message?

        options = options.merge(stream_reply: false)
        if !Reply.personal_dialog?(post.topic)
          # Only the form of a topic keeps the posts of other people apart, for the gateway to drop.
          options = options.merge(context_style: :topic, auto_set_title: false)
          next super(post, **options, &block)
        end
        next if options[:existing_reply_post] && !Dialog.continues?(post)

        reply = super(post, **options, context_style: nil, &block)
        # Discourse AI names a dialog only by an answer to its first message.
        title_playground(reply, post.user) if wb_ask_ai_link_untitled?(post, reply, options)
        reply
      end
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
