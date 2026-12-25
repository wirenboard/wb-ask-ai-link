# frozen_string_literal: true

RSpec.describe WbAskAiLink::CompletionPatch do
  fab!(:gateway_model, :vllm_model)
  fab!(:other_model) { Fabricate(:vllm_model, url: "https://other.test/v1/chat/completions") }
  fab!(:agent) { Fabricate(:ai_agent, default_llm: gateway_model) }
  fab!(:author, :user)
  fab!(:topic) { Fabricate(:topic, user: author) }
  fab!(:question) { Fabricate(:post, topic:, user: author) }

  let(:completion_body) do
    {
      id: "cmpl-gateway",
      object: "chat.completion",
      choices: [
        { index: 0, message: { role: "assistant", content: "Ответ" }, finish_reason: "stop" },
      ],
      usage: {
        prompt_tokens: 1,
        completion_tokens: 1,
        total_tokens: 2,
      },
    }.to_json
  end

  before do
    SiteSetting.discourse_ai_enabled = true
    enable_current_plugin
    SiteSetting.wb_ask_ai_link_agent_id = agent.id
    WbAskAiLink::RequestHeadersProvider.register!
  end

  def gateway_headers(
    model: gateway_model,
    feature_name: "bot",
    post: question,
    responses: [{ status: 200, body: completion_body }],
    streaming: false
  )
    captured = []
    stub_request(:post, model.url)
      .with do |request|
        captured << request.headers.select { |name, _| name.start_with?("X-Ask-Ai") }
        true
      end
      .to_return(*responses)

    prompt = bot_prompt(post)
    llm = DiscourseAi::Completions::Llm.proxy(model)
    if streaming
      llm.generate(prompt, user: post.user, feature_name:) { |_partial| }
    else
      llm.generate(prompt, user: post.user, feature_name:)
    end
    captured
  end

  def bot_prompt(post)
    DiscourseAi::Completions::Prompt.new(
      "You are a bot",
      messages: [{ type: :user, content: "Вопрос" }],
      topic_id: post.topic_id,
      post_id: post.id,
    )
  end

  def gateway_request_keys
    Discourse.redis.keys("#{WbAskAiLink::Turn::REDIS_PREFIX}*")
  end

  describe "#perform_completion!" do
    it "sends the turn headers on a bot request to the gateway agent model" do
      headers = gateway_headers.sole

      expect(headers).to include(
        "X-Ask-Ai-Topic-Id" => topic.id.to_s,
        "X-Ask-Ai-Post-Id" => question.id.to_s,
        "X-Ask-Ai-User-Id" => author.id.to_s,
        "X-Ask-Ai-Context-Usernames" => "#{author.username},User",
        "X-Ask-Ai-Private" => "0",
      )
      expect(headers["X-Ask-Ai-Request-Id"]).to match(/\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/)
    end

    it "sends the AI footer percent-encoded, and none when the setting is empty" do
      SiteSetting.wb_ask_ai_link_reply_footer = "Сгенерировано ИИ — перепроверяйте."

      footer = gateway_headers.sole["X-Ask-Ai-Reply-Footer"]
      expect(footer).to match(/\A[\x21-\x7e]+\z/)
      expect(CGI.unescape(footer)).to eq("Сгенерировано ИИ — перепроверяйте.")

      SiteSetting.wb_ask_ai_link_reply_footer = ""
      expect(gateway_headers.sole).not_to have_key("X-Ask-Ai-Reply-Footer")

      expect { SiteSetting.wb_ask_ai_link_reply_footer = "Я" * 501 }.to raise_error(
        Discourse::InvalidParameters,
      )
    end

    it "remembers the turn IDs for the events route" do
      request_id = gateway_headers.sole["X-Ask-Ai-Request-Id"]
      key = "#{WbAskAiLink::Turn::REDIS_PREFIX}#{request_id}"

      expect(JSON.parse(Discourse.redis.get(key))).to eq(
        "topic_id" => topic.id,
        "post_id" => question.id,
        "user_id" => author.id,
      )
      expect(Discourse.redis.ttl(key)).to be_between(1, 15.minutes.to_i)
    end

    it "sends no turn headers to other models, other features or when the plugin is disabled" do
      expect(gateway_headers(model: other_model)).to contain_exactly({})
      expect(gateway_headers(feature_name: "summarize")).to contain_exactly({})

      SiteSetting.wb_ask_ai_link_enabled = false
      expect(gateway_headers).to contain_exactly({})
    end

    it "sends a request to compress the history only to other models" do
      expect(gateway_headers(feature_name: "context_compression", streaming: true)).to be_empty
      other = gateway_headers(model: other_model, feature_name: "context_compression")
      expect(other).to contain_exactly({})

      SiteSetting.wb_ask_ai_link_enabled = false
      expect(gateway_headers(feature_name: "context_compression")).to contain_exactly({})
    end

    it "keeps the request ID across retries of the same turn" do
      headers =
        gateway_headers(responses: [{ status: 500 }, { status: 200, body: completion_body }])

      expect(headers.size).to eq(2)
      expect(headers.map { |request| request["X-Ask-Ai-Request-Id"] }.uniq.size).to eq(1)
    end

    it "remembers one turn when a non-streaming model replays the request" do
      gateway_model.update!(provider_params: { disable_streaming: true })

      expect { gateway_headers(streaming: true) }.to change { gateway_request_keys.size }.by(1)
    end

    it "remembers no turn when the quota stops the request before it is sent" do
      quota_group = Fabricate(:group).tap { |group| group.add(author) }
      quota = Fabricate(:llm_quota, group: quota_group, llm_model: gateway_model, max_usages: 1)
      Fabricate(:llm_quota_usage, user: author, llm_quota: quota, usages: 2)
      keys_before = gateway_request_keys.size

      expect { gateway_headers }.to raise_error(LlmQuotaUsage::QuotaExceededError)
      expect(gateway_request_keys.size).to eq(keys_before)
    end

    it "uses the site default model when the gateway agent has none" do
      agent.update!(default_llm: nil)
      # The setting validator probes the model before saving: once plain, once streamed.
      streamed_chunk = { choices: [{ index: 0, delta: { content: "Ответ" } }] }.to_json
      stub_request(:post, gateway_model.url).to_return(
        { status: 200, body: completion_body },
        { status: 200, body: "data: #{streamed_chunk}\n\ndata: [DONE]\n\n" },
      )
      SiteSetting.ai_default_llm_model = gateway_model.id

      expect(gateway_headers.sole["X-Ask-Ai-Post-Id"]).to eq(question.id.to_s)
    end

    it "sends no turn headers when the gateway agent model is not a vLLM model" do
      gemini_model = Fabricate(:gemini_interactions_model)
      agent.update!(default_llm: gemini_model)
      captured = nil
      stub =
        stub_request(:post, /#{Regexp.escape(gemini_model.url)}/)
          .with do |request|
            captured = request.headers
            true
          end
          .to_return(status: 400, body: "{}")

      expect {
        DiscourseAi::Completions::Llm.proxy(gemini_model).generate(
          bot_prompt(question),
          user: author,
          feature_name: "bot",
        )
      }.to raise_error(StandardError)
      expect(stub).to have_been_requested
      expect(captured.keys.grep(/Ask-Ai/)).to be_empty
    end

    it "sends nothing for a user without consent to the current text and cancels the reply" do
      consent_group = Fabricate(:group).tap { |group| group.add(author) }
      SiteSetting.wb_ask_ai_link_consent_group = consent_group.id.to_s
      cancel_manager = DiscourseAi::Completions::CancelManager.new
      gateway = stub_request(:post, gateway_model.url)

      DiscourseAi::Completions::Llm.proxy(gateway_model).generate(
        bot_prompt(question),
        user: author,
        feature_name: "bot",
        cancel_manager:,
      )

      expect(gateway).not_to have_been_requested
      expect(cancel_manager).to be_cancelled
      expect(gateway_request_keys).to be_empty

      WbAskAiLink::Consent.give!(author)
      expect(gateway_headers.sole["X-Ask-Ai-Post-Id"]).to eq(question.id.to_s)

      SiteSetting.wb_ask_ai_link_consent_version = "2"
      expect(gateway_headers).to be_empty
    end

    it "marks private messages and whispers as private" do
      private_topic = Fabricate(:private_message_topic, user: author)
      private_post = Fabricate(:post, topic: private_topic, user: author)
      whisper = Fabricate(:post, topic:, user: Fabricate(:admin), post_type: Post.types[:whisper])

      expect(gateway_headers(post: private_post).sole["X-Ask-Ai-Private"]).to eq("1")
      expect(gateway_headers(post: whisper).sole["X-Ask-Ai-Private"]).to eq("1")
    end
  end

  describe "turn events" do
    def turn_events
      channel = WbAskAiLink::TurnEvents.channel(topic.id)
      MessageBus.track_publish(channel) { yield }.map(&:data)
    end

    it "publishes started once per turn, retries included" do
      events =
        turn_events do
          gateway_headers(responses: [{ status: 500 }, { status: 200, body: completion_body }])
        end

      expect(events.sole).to include(
        "event" => "started",
        "post_id" => question.id,
        "user_id" => author.id,
        "started_at" => a_kind_of(String),
      )
      expect(WbAskAiLink::TurnEvents.active_turns(topic.id).sole).to include(
        "post_id" => question.id,
        "request_id" => events.sole["request_id"],
      )
    end

    it "publishes failed with the quota reason when the quota stops the request" do
      quota_group = Fabricate(:group).tap { |group| group.add(author) }
      quota = Fabricate(:llm_quota, group: quota_group, llm_model: gateway_model, max_usages: 1)
      Fabricate(:llm_quota_usage, user: author, llm_quota: quota, usages: 2)

      events =
        turn_events { expect { gateway_headers }.to raise_error(LlmQuotaUsage::QuotaExceededError) }

      expect(events.sole).to include("event" => "failed", "reason" => "quota")
    end

    it "publishes failed with the unavailable reason when retries run out and clears the turn" do
      events =
        turn_events do
          expect { gateway_headers(responses: [{ status: 503 }] * 3) }.to raise_error(
            DiscourseAi::Completions::Endpoints::Base::CompletionFailed,
          )
        end

      expect(events.map { |event| event["event"] }).to eq(%w[started failed])
      expect(events.last["reason"]).to eq("gateway_unavailable")
      expect(WbAskAiLink::TurnEvents.active_turns(topic.id)).to be_empty
    end

    it "publishes no second failed when the gateway already closed the turn" do
      stub_request(:post, gateway_model.url)
        .with do |request|
          WbAskAiLink::Turn.close(request.headers["X-Ask-Ai-Request-Id"])
          true
        end
        .to_return(status: 400)

      events =
        turn_events do
          expect {
            DiscourseAi::Completions::Llm.proxy(gateway_model).generate(
              bot_prompt(question),
              user: author,
              feature_name: "bot",
            )
          }.to raise_error(DiscourseAi::Completions::Endpoints::Base::CompletionFailed)
        end

      expect(events.map { |event| event["event"] }).to eq(%w[started])
    end

    it "keeps the original error when publishing failed breaks" do
      quota_group = Fabricate(:group).tap { |group| group.add(author) }
      quota = Fabricate(:llm_quota, group: quota_group, llm_model: gateway_model, max_usages: 1)
      Fabricate(:llm_quota_usage, user: author, llm_quota: quota, usages: 2)
      allow(WbAskAiLink::TurnEvents).to receive(:emit).and_raise(Redis::CannotConnectError)

      expect { gateway_headers }.to raise_error(LlmQuotaUsage::QuotaExceededError)
    end

    it "keeps the turn headers when Redis cannot remember the turn" do
      allow(WbAskAiLink::Turn).to receive(:remember).and_raise(Redis::CannotConnectError)

      expect(gateway_headers.sole["X-Ask-Ai-Post-Id"]).to eq(question.id.to_s)
    end

    it "publishes nothing for requests that are not gateway turns and keeps their errors" do
      events =
        turn_events do
          gateway_headers(feature_name: "summarize")
          expect {
            gateway_headers(feature_name: "summarize", responses: [{ status: 400 }])
          }.to raise_error(DiscourseAi::Completions::Endpoints::Base::CompletionFailed)
        end

      expect(events).to be_empty
    end
  end

  describe "context usernames" do
    fab!(:engineers, :group)
    fab!(:engineer) { Fabricate(:user).tap { |user| engineers.add(user) } }

    def context_usernames(post: question)
      gateway_headers(post:).sole["X-Ask-Ai-Context-Usernames"].split(",")
    end

    it "passes engineers who posted in the topic and leaves out other participants" do
      outsider = Fabricate(:user)
      Fabricate(:post, topic:, user: engineer)
      Fabricate(:post, topic:, user: outsider)
      SiteSetting.wb_ask_ai_link_context_groups = engineers.id.to_s

      expect(context_usernames).to contain_exactly(author.username, engineer.username, "User")
    end

    it "leaves out the topic author when an engineer calls the bot outside a dialog" do
      engineer_post = Fabricate(:post, topic:, user: engineer)

      expect(context_usernames(post: engineer_post)).to contain_exactly(engineer.username, "User")
    end

    it "leaves out engineers whose only posts in the topic are whispers" do
      Fabricate(:post, topic:, user: engineer, post_type: Post.types[:whisper])
      SiteSetting.wb_ask_ai_link_context_groups = engineers.id.to_s

      expect(context_usernames).to contain_exactly(author.username, "User")
    end

    it "passes the topic author of a dialog when an engineer calls the bot" do
      topic.custom_fields[WbAskAiLink::DIALOG_AGENT_FIELD] = agent.id
      topic.save_custom_fields
      engineer_post = Fabricate(:post, topic:, user: engineer)

      expect(context_usernames(post: engineer_post)).to contain_exactly(
        engineer.username,
        author.username,
        "User",
      )
    end

    it "passes the topic author of a dialog who consented when the check is on" do
      topic.custom_fields[WbAskAiLink::DIALOG_AGENT_FIELD] = agent.id
      topic.save_custom_fields
      SiteSetting.wb_ask_ai_link_consent_group = Fabricate(:group).id.to_s
      WbAskAiLink::Consent.give!(author)
      WbAskAiLink::Consent.give!(engineer)
      engineer_post = Fabricate(:post, topic:, user: engineer)

      expect(context_usernames(post: engineer_post)).to contain_exactly(
        engineer.username,
        author.username,
        "User",
      )
    end

    it "leaves out the topic author of a dialog without consent when the check is on" do
      topic.custom_fields[WbAskAiLink::DIALOG_AGENT_FIELD] = agent.id
      topic.save_custom_fields
      SiteSetting.wb_ask_ai_link_consent_group = Fabricate(:group).id.to_s
      WbAskAiLink::Consent.give!(engineer)
      engineer_post = Fabricate(:post, topic:, user: engineer)

      expect(context_usernames(post: engineer_post)).to contain_exactly(engineer.username, "User")
    end
  end

  describe "upstream contract pins" do
    it "relies on the Discourse AI internals it overrides" do
      original =
        DiscourseAi::Completions::Endpoints::Base.instance_method(:perform_completion!).super_method

      expect(original.owner).to eq(DiscourseAi::Completions::Endpoints::Base)
      expect(original.parameters).to include(
        %i[req dialect],
        %i[req user],
        %i[key feature_name],
        %i[key feature_context],
        %i[key cancel_manager],
      )
      expect(DiscourseAi::Completions::CancelManager.instance_methods).to include(
        :cancel!,
        :cancelled?,
      )
      expect(DiscourseAi::Completions::Endpoints::Vllm.ancestors).to include(described_class)
      expect(DiscourseAi::RequestHeaders::Context.members).to include(:feature_context)
      expect(DiscourseAi::Completions::Prompt.instance_methods).to include(:topic_id, :post_id)
      expect(DiscourseAi::Completions::Endpoints::Base::CompletionFailed).to be < StandardError
      expect(DiscourseAi::AiBot::POST_AI_AGENT_ID_FIELD).to eq("ai_agent_id")

      hand_over =
        DiscourseAi::AiBot::Playground.instance_method(:update_playground_with).super_method
      expect(hand_over.owner).to eq(DiscourseAi::AiBot::Playground)
      expect(hand_over.parameters).to eq([%i[req post], %i[key authorization_user]])
      reply_to = DiscourseAi::AiBot::Playground.instance_method(:reply_to).super_method
      expect(reply_to.owner).to eq(DiscourseAi::AiBot::Playground)
      expect(reply_to.parameters).to eq([%i[req post], %i[keyrest options], %i[block block]])
      expect(
        DiscourseAi::AiBot::Playground.instance_method(:reply_to_unlocked).parameters,
      ).to include(%i[key context_style], %i[key stream_reply], %i[key existing_reply_post])
    end
  end
end
