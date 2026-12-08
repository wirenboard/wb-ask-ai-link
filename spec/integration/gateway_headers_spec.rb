# frozen_string_literal: true

RSpec.describe "Gateway headers on a bot reply" do
  fab!(:gateway_model, :vllm_model)
  fab!(:agent) { Fabricate(:ai_agent, default_llm: gateway_model).tap(&:ensure_user!) }
  fab!(:author, :user)
  fab!(:question) { Fabricate(:post, user: author) }

  let(:streamed_answer) do
    chunk = {
      id: "cmpl-gateway",
      object: "chat.completion.chunk",
      choices: [{ index: 0, delta: { content: "Ответ шлюза" }, finish_reason: nil }],
    }
    done = { id: "cmpl-gateway", choices: [{ index: 0, delta: {}, finish_reason: "stop" }] }
    "data: #{chunk.to_json}\n\ndata: #{done.to_json}\n\ndata: [DONE]\n\n"
  end

  before do
    SiteSetting.discourse_ai_enabled = true
    enable_current_plugin
    SiteSetting.wb_ask_ai_link_agent_id = agent.id
    WbAskAiLink::RequestHeadersProvider.register!
  end

  it "identifies the author of the answered post, not the bot" do
    captured = nil
    stub_request(:post, gateway_model.url)
      .with do |request|
        captured = request.headers
        true
      end
      .to_return(status: 200, body: streamed_answer)

    DiscourseAi::AiBot::Playground.reply_to_post(post: question, agent_id: agent.id)

    expect(captured).to include(
      "X-Ask-Ai-Topic-Id" => question.topic_id.to_s,
      "X-Ask-Ai-Post-Id" => question.id.to_s,
      "X-Ask-Ai-User-Id" => author.id.to_s,
    )
    expect(question.topic.posts.last.user).to eq(agent.user)
  end

  it "sends nothing and posts no reply for a caller without consent" do
    SiteSetting.wb_ask_ai_link_consent_group = Fabricate(:group).id.to_s
    gateway = stub_request(:post, gateway_model.url).to_return(status: 200, body: streamed_answer)

    expect {
      DiscourseAi::AiBot::Playground.reply_to_post(post: question, agent_id: agent.id)
    }.not_to change { Post.count }
    expect(gateway).not_to have_been_requested
  end

  describe "turn events" do
    def turn_events(topic_id = question.topic_id, &block)
      MessageBus.track_publish(WbAskAiLink::TurnEvents.channel(topic_id), &block).map(&:data)
    end

    it "publishes started, then answered with the bot reply, and clears the turn" do
      stub_request(:post, gateway_model.url).to_return(status: 200, body: streamed_answer)

      events =
        turn_events do
          DiscourseAi::AiBot::Playground.reply_to_post(post: question, agent_id: agent.id)
        end

      reply = question.topic.posts.last
      expect(events.map { |event| event["event"] }).to eq(%w[started answered])
      expect(events.last).to include(
        "post_id" => question.id,
        "user_id" => author.id,
        "request_id" => events.first["request_id"],
        "reply_post_id" => reply.id,
        "reply_post_number" => reply.post_number,
      )
      expect(WbAskAiLink::TurnEvents.active_turns(question.topic_id)).to be_empty
    end

    it "publishes answered when Retry rewrites the bot post" do
      agent.update!(allowed_group_ids: [Group::AUTO_GROUPS[:everyone]])
      SiteSetting.ai_bot_allowed_groups = Group::AUTO_GROUPS[:everyone].to_s
      stub_request(:post, gateway_model.url).to_return(
        { status: 200, body: streamed_answer },
        { status: 200, body: streamed_answer.sub("Ответ шлюза", "Новый ответ шлюза") },
      )
      DiscourseAi::AiBot::Playground.reply_to_post(post: question, agent_id: agent.id)
      reply = question.topic.posts.last

      events =
        turn_events do
          Jobs::CreateAiReply.new.execute(
            post_id: question.id,
            bot_user_id: reply.user_id,
            agent_id: agent.id,
            authorization_user_id: author.id,
            visibility_user_id: author.id,
            reply_post_id: reply.id,
          )
        end

      expect(events.map { |event| event["event"] }).to eq(%w[started answered])
      expect(events.last).to include(
        "request_id" => events.first["request_id"],
        "reply_post_id" => reply.id,
      )
    end

    it "publishes answered in a private message once the bot fills its post" do
      private_topic = Fabricate(:private_message_topic, user: author)
      private_topic.topic_allowed_users.create!(user: agent.user)
      earlier_question = Fabricate(:post, topic: private_topic, user: author)
      earlier_request_id = SecureRandom.uuid
      earlier_turn = {
        "request_id" => earlier_request_id,
        "topic_id" => private_topic.id,
        "post_id" => earlier_question.id,
        "user_id" => author.id,
      }
      WbAskAiLink::Turn.remember(earlier_turn)
      WbAskAiLink::TurnEvents.started(earlier_turn)
      WbAskAiLink::TurnEvents.from_gateway(earlier_turn, "finished", {})
      private_question = Fabricate(:post, topic: private_topic, user: author)
      stub_request(:post, gateway_model.url).to_return(status: 200, body: streamed_answer)

      events =
        turn_events(private_topic.id) do
          DiscourseAi::AiBot::Playground.reply_to_post(
            post: private_question,
            agent_id: agent.id,
            stream_reply: true,
          )
        end

      reply = private_topic.posts.last
      expect(events.map { |event| event["event"] }).to eq(%w[started answered])
      expect(events.last).to include("post_id" => private_question.id, "reply_post_id" => reply.id)
      expect(reply.raw).to include("Ответ шлюза")
    end

    it "publishes answered for another agent that answers through the gateway model" do
      other_agent = Fabricate(:ai_agent, default_llm: gateway_model).tap(&:ensure_user!)
      private_topic = Fabricate(:private_message_topic, user: author)
      private_topic.topic_allowed_users.create!(user: other_agent.user)
      private_question = Fabricate(:post, topic: private_topic, user: author)
      stub_request(:post, gateway_model.url).to_return(status: 200, body: streamed_answer)

      events =
        turn_events(private_topic.id) do
          DiscourseAi::AiBot::Playground.reply_to_post(
            post: private_question,
            agent_id: other_agent.id,
            stream_reply: true,
          )
        end

      expect(events.map { |event| event["event"] }).to eq(%w[started answered])
      expect(events.last).to include("reply_post_id" => private_topic.posts.last.id)
    end

    it "publishes no answered for a reply of the gateway agent through another model" do
      WbAskAiLink::TurnEvents.started(
        "request_id" => SecureRandom.uuid,
        "topic_id" => question.topic_id,
        "post_id" => question.id,
        "user_id" => author.id,
      )

      events =
        turn_events do
          PostCreator.create!(
            agent.user,
            topic_id: question.topic_id,
            raw: "Ответ другой модели",
            custom_fields: {
              DiscourseAi::AiBot::POST_AI_AGENT_ID_FIELD => agent.id,
              DiscourseAi::AiBot::POST_AI_LLM_MODEL_ID_FIELD => Fabricate(:llm_model).id,
            },
          )
        end

      expect(events).to be_empty
      expect(WbAskAiLink::TurnEvents.active_turns(question.topic_id).size).to eq(1)
    end
  end
end
