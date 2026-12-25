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

  # Subscribing from this id, the client misses no event after the topic JSON. Read before the
  # turns: an event between the two reads comes twice, which the client takes, and is not lost.
  add_to_serializer(
    :topic_view,
    :wb_ask_ai_link_message_bus_last_id,
    include_condition: -> { SiteSetting.wb_ask_ai_link_enabled },
  ) { MessageBus.last_id(WbAskAiLink::TurnEvents.channel(object.topic.id)) }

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

  add_to_serializer(
    :topic_view,
    :wb_ask_ai_link_answered,
    include_condition: -> { SiteSetting.wb_ask_ai_link_enabled },
  ) { WbAskAiLink::Reply.answered?(object.topic) }

  # Only to the author, who may have missed the channel message: a new topic subscribes after it.
  add_to_serializer(
    :topic_view,
    :wb_ask_ai_link_consent_post_id,
    include_condition: -> { SiteSetting.wb_ask_ai_link_enabled && scope.user.present? },
  ) { WbAskAiLink::Consent.requested_post_id(object.topic.id, scope.user) }

  # The same rule as the rating comment; Discourse AI preloads the agent field in a topic.
  add_to_serializer(
    :post,
    :wb_ask_ai_link_gateway_reply,
    include_condition: -> do
      object.user_id.to_i.negative? && WbAskAiLink::TurnEvents.gateway_reply?(object.custom_fields)
    end,
  ) { true }

  # Discourse AI reloads its lib in development, which empties the header providers.
  reloadable_patch do
    DiscourseAi::Completions::Endpoints::Base.prepend(WbAskAiLink::CompletionPatch)
    DiscourseAi::AiBot::Playground.prepend(WbAskAiLink::PlaygroundPatch)
    WbAskAiLink::RequestHeadersProvider.register!
  end
end
