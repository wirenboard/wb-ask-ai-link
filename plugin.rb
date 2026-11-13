# frozen_string_literal: true

# name: wb-ask-ai-link
# about: Bridges Discourse AI and an external agent gateway with an OpenAI-compatible API
# version: 0.0.1
# authors: Wiren Board
# url: https://github.com/wirenboard/wb-ask-ai-link
# required_version: 2026.10.0

enabled_site_setting :wb_ask_ai_link_enabled

module ::WbAskAiLink
  PLUGIN_NAME = "wb-ask-ai-link"
  DIALOG_AGENT_FIELD = "wb_ask_ai_link_dialog_agent_id"
end

require_relative "lib/wb_ask_ai_link/engine"

add_api_key_scope(:wb_ask_ai_link, { post_event: { actions: %w[wb_ask_ai_link/events#create] } })

after_initialize do
  register_topic_custom_field_type(WbAskAiLink::DIALOG_AGENT_FIELD, :integer)
  register_post_custom_field_type(WbAskAiLink::Feedback::COMMENT_FIELD, :json)

  # Separate handlers: an error in one does not skip the others.
  on(:post_created) { |post, opts| WbAskAiLink::TurnEvents.reply_created(post, opts) }
  on(:post_created) { |post| WbAskAiLink::Consent.check_call(post) }
  on(:post_created) { |post, opts| WbAskAiLink::Dialog.post_created(post, opts) }
  on(:post_edited) { |post| WbAskAiLink::TurnEvents.reply_edited(post) }

  add_to_serializer(
    :topic_view,
    :wb_ask_ai_link_turns,
    include_condition: -> { SiteSetting.wb_ask_ai_link_enabled },
  ) { WbAskAiLink::TurnEvents.visible_turns(object.topic.id, scope) }

  add_to_serializer(
    :current_user,
    :wb_ask_ai_link_stops_others,
    include_condition: -> { SiteSetting.wb_ask_ai_link_enabled },
  ) { object.in_any_groups?(SiteSetting.wb_ask_ai_link_stop_groups_map) }

  # Subscribing from this id, the client misses no event between the topic JSON and its subscription.
  add_to_serializer(
    :topic_view,
    :wb_ask_ai_link_message_bus_last_id,
    include_condition: -> { SiteSetting.wb_ask_ai_link_enabled },
  ) { MessageBus.last_id(WbAskAiLink::TurnEvents.channel(object.topic.id)) }

  add_to_serializer(
    :topic_view,
    :wb_ask_ai_link_answered,
    include_condition: -> { SiteSetting.wb_ask_ai_link_enabled },
  ) do
    bot_user_id = WbAskAiLink::Reply.agent&.user_id
    bot_user_id.present? && Post.where(topic_id: object.topic.id, user_id: bot_user_id).exists?
  end

  # Discourse AI reloads its lib in development, which empties the header providers.
  reloadable_patch do
    DiscourseAi::Completions::Endpoints::Base.prepend(WbAskAiLink::CompletionPatch)
    WbAskAiLink::RequestHeadersProvider.register!
  end
end
