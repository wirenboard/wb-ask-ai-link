# frozen_string_literal: true

RSpec.describe WbAskAiLink::PostsController do
  fab!(:gateway_model) { Fabricate(:vllm_model, api_key: "gateway-model-key") }
  fab!(:agent) do
    Fabricate(
      :ai_agent,
      default_llm: gateway_model,
      allowed_group_ids: [Group::AUTO_GROUPS[:everyone]],
    ).tap(&:ensure_user!)
  end
  fab!(:author) { Fabricate(:user, refresh_auto_groups: true) }
  fab!(:topic) { Fabricate(:topic, user: author) }
  fab!(:question) { Fabricate(:post, topic:, user: author) }

  let(:gateway_url) { "https://test.dev" }
  let(:streamed_answer) do
    chunk = { choices: [{ index: 0, delta: { content: "Ответ шлюза" }, finish_reason: nil }] }
    done = { choices: [{ index: 0, delta: {}, finish_reason: "stop" }] }
    "data: #{chunk.to_json}\n\ndata: #{done.to_json}\n\ndata: [DONE]\n\n"
  end

  before do
    SiteSetting.discourse_ai_enabled = true
    enable_current_plugin
    SiteSetting.wb_ask_ai_link_agent_id = agent.id
    SiteSetting.wb_ask_ai_link_gateway_url = gateway_url
    SiteSetting.ai_bot_allowed_groups = Group::AUTO_GROUPS[:trust_level_0].to_s
    SiteSetting.ai_bot_enabled = true
    WbAskAiLink::RequestHeadersProvider.register!
  end

  def turn_events(&block)
    MessageBus.track_publish(WbAskAiLink::TurnEvents.channel(topic.id), &block).map(&:data)
  end

  def ask(post = question)
    post "/wb-ask-ai-link/posts/#{post.id}/ask.json"
  end

  def stop(post = question)
    post "/wb-ask-ai-link/posts/#{post.id}/stop.json"
  end

  def turn
    WbAskAiLink::TurnEvents.turn_for(question)
  end

  it "refuses anonymous users" do
    ask
    expect(response.status).to eq(403)
  end

  describe "#ask" do
    before { sign_in(author) }

    it "queues one reply per post, marks the dialog and publishes queued" do
      events = turn_events { ask }

      expect(response.status).to eq(202)
      expect(response.parsed_body["already"]).to eq(false)
      expect(events.sole).to include(
        "event" => "queued",
        "post_id" => question.id,
        "user_id" => author.id,
        "queued_at" => a_kind_of(String),
      )
      expect(job_enqueued?(job: :wb_ask_ai_link_reply, args: { post_id: question.id })).to eq(true)
      expect(topic.reload.custom_fields[WbAskAiLink::DIALOG_AGENT_FIELD]).to eq(agent.id)

      expect { ask }.not_to change { Jobs::WbAskAiLinkReply.jobs.size }
      expect(response.status).to eq(200)
      expect(response.parsed_body["already"]).to eq(true)
    end

    it "answers through the gateway and publishes the whole turn" do
      Jobs.run_immediately!
      stub_request(:post, gateway_model.url).to_return(status: 200, body: streamed_answer)

      events = turn_events { ask }

      reply = topic.posts.last
      expect(reply.user).to eq(agent.user)
      expect(events.map { |event| event["event"] }).to eq(%w[queued started answered])
      expect(events.last).to include("post_id" => question.id, "reply_post_id" => reply.id)
    end

    it "tells the client in the topic JSON whether the bot answered and where the channel is" do
      get "/t/#{topic.id}.json"
      expect(response.parsed_body).to include("wb_ask_ai_link_answered" => false)
      last_id = response.parsed_body["wb_ask_ai_link_message_bus_last_id"]
      keys = response.parsed_body.keys
      expect(keys.index("wb_ask_ai_link_message_bus_last_id")).to be <
        keys.index("wb_ask_ai_link_turns")

      WbAskAiLink::TurnEvents.own_event(question, "stopped")
      Fabricate(:post, topic:, user: agent.user)

      get "/t/#{topic.id}.json"
      expect(response.parsed_body).to include("wb_ask_ai_link_answered" => true)
      expect(response.parsed_body["wb_ask_ai_link_message_bus_last_id"]).to be > last_id
    end

    it "refuses once the gateway bot answered in the topic, whatever the reply lock" do
      Fabricate(:post, topic:, user: agent.user)

      expect { ask }.not_to change { Jobs::WbAskAiLinkReply.jobs.size }
      expect(response.status).to eq(403)
    end

    it "keeps a consent request in the topic JSON for its author until they consent" do
      SiteSetting.wb_ask_ai_link_consent_group = Fabricate(:group).id.to_s
      call = PostCreator.create!(author, topic_id: topic.id, raw: "@#{agent.user.username} помоги")

      get "/t/#{topic.id}.json"
      expect(response.parsed_body["wb_ask_ai_link_consent_post_id"]).to eq(call.id)

      sign_in(Fabricate(:user))
      get "/t/#{topic.id}.json"
      expect(response.parsed_body["wb_ask_ai_link_consent_post_id"]).to be_nil

      sign_in(author)
      WbAskAiLink::Consent.give!(author)
      get "/t/#{topic.id}.json"
      expect(response.parsed_body["wb_ask_ai_link_consent_post_id"]).to be_nil
    end

    it "refuses posts other than the first post of the author's own topic" do
      reply = Fabricate(:post, topic:, user: author)
      ask(reply)
      expect(response.status).to eq(403)

      sign_in(Fabricate(:user))
      ask
      expect(response.status).to eq(403)
    end

    it "refuses closed topics and authors outside the Discourse AI groups" do
      topic.update!(closed: true)
      ask
      expect(response.status).to eq(403)

      topic.update!(closed: false)
      SiteSetting.ai_bot_allowed_groups = Group::AUTO_GROUPS[:staff].to_s
      ask
      expect(response.status).to eq(403)

      SiteSetting.ai_bot_allowed_groups = Group::AUTO_GROUPS[:trust_level_0].to_s
      agent.update!(allowed_group_ids: [Group::AUTO_GROUPS[:staff]])
      ask
      expect(response.status).to eq(403)
    end

    it "refuses while the Discourse AI bot is switched off" do
      SiteSetting.ai_bot_enabled = false

      ask
      expect(response.status).to eq(403)
    end

    it "refuses silenced authors and categories they may only read" do
      author.update!(silenced_till: 1.year.from_now)
      ask
      expect(response.status).to eq(403)

      author.update!(silenced_till: nil)
      read_only = Fabricate(:category)
      read_only.set_permissions(everyone: :readonly)
      read_only.save!
      topic.update!(category: read_only)
      ask
      expect(response.status).to eq(403)
    end

    it "refuses when the agent model is not the gateway vLLM model" do
      agent.update!(default_llm: Fabricate(:llm_model))

      ask
      expect(response.status).to eq(403)
    end

    it "asks for consent first when the consent group is in both Discourse AI locks" do
      consent_group = Fabricate(:group)
      SiteSetting.wb_ask_ai_link_consent_group = consent_group.id.to_s
      SiteSetting.ai_bot_allowed_groups = consent_group.id.to_s
      agent.update!(allowed_group_ids: [consent_group.id])

      ask
      expect(response.status).to eq(403)
      expect(response.parsed_body["extras"]).to eq("consent_required" => true)

      WbAskAiLink::Consent.give!(author)
      ask
      expect(response.status).to eq(202)
    end

    it "queues nothing over a turn that already runs on the post" do
      WbAskAiLink::TurnEvents.started(
        "request_id" => SecureRandom.uuid,
        "topic_id" => topic.id,
        "post_id" => question.id,
        "user_id" => author.id,
      )

      expect { ask }.not_to change { Jobs::WbAskAiLinkReply.jobs.size }
      expect(response.parsed_body["already"]).to eq(true)
    end

    it "asks for consent first when the check is on" do
      consent_group = Fabricate(:group)
      SiteSetting.wb_ask_ai_link_consent_group = consent_group.id.to_s

      ask
      expect(response.status).to eq(403)
      expect(response.parsed_body["extras"]).to eq("consent_required" => true)

      WbAskAiLink::Consent.give!(author)
      ask
      expect(response.status).to eq(202)
    end
  end

  describe "the reply job" do
    def queued_token
      Jobs::WbAskAiLinkReply.jobs.last["args"].first["token"]
    end

    before { sign_in(author) }

    it "reports a turn it may no longer run and frees the post" do
      ask
      topic.update!(closed: true)

      events =
        turn_events do
          Jobs::WbAskAiLinkReply.new.execute(post_id: question.id, token: queued_token)
        end

      expect(events.sole).to include("event" => "failed", "reason" => "not_allowed")
      expect(turn).to be_nil
      topic.update!(closed: false)
      ask
      expect(response.status).to eq(202)
    end

    it "reports a turn that failed before reaching the gateway and keeps the error" do
      ask
      allow(DiscourseAi::AiBot::Playground).to receive(:reply_to_post).and_raise(
        StandardError,
        "route failed",
      )

      events =
        turn_events do
          expect {
            Jobs::WbAskAiLinkReply.new.execute(post_id: question.id, token: queued_token)
          }.to raise_error(StandardError, "route failed")
        end

      expect(events.sole).to include("event" => "failed", "reason" => "error")
    end

    it "keeps the original error when reporting the lost turn fails too" do
      ask
      allow(DiscourseAi::AiBot::Playground).to receive(:reply_to_post).and_raise(
        StandardError,
        "route failed",
      )
      allow(WbAskAiLink::TurnEvents).to receive(:own_event).and_raise(Redis::CannotConnectError)

      expect {
        Jobs::WbAskAiLinkReply.new.execute(post_id: question.id, token: queued_token)
      }.to raise_error(StandardError, "route failed")
    end

    it "honours a stop that came while the job waited for the topic reply lock" do
      ask
      token = queued_token
      allow(DiscourseAi::AiBot::Playground).to receive(:reply_to_post)
      allow(DiscourseAi::AiBot::ReplyLock).to receive(
        :synchronize,
      ).and_wrap_original do |original, key, &block|
        WbAskAiLink::Reply.stop(question)
        original.call(key, &block)
      end

      Jobs::WbAskAiLinkReply.new.execute(post_id: question.id, token:)

      expect(DiscourseAi::AiBot::Playground).not_to have_received(:reply_to_post)
    end

    it "sends nothing when a stop comes while the reply is being built" do
      ask
      token = queued_token
      gateway = stub_request(:post, gateway_model.url).to_return(status: 200, body: streamed_answer)
      allow(WbAskAiLink::Turn).to receive(:attach).and_wrap_original do |original, *args|
        WbAskAiLink::Reply.stop(question)
        original.call(*args)
      end

      events = turn_events { Jobs::WbAskAiLinkReply.new.execute(post_id: question.id, token:) }

      expect(gateway).not_to have_been_requested
      expect(events.map { |event| event["event"] }).to eq(%w[stopped])
      expect(topic.posts.where(user: agent.user)).to be_empty
      expect(turn).to be_nil
    end

    it "takes the topic reply lock of Discourse AI, which then does not lock again" do
      Jobs.run_immediately!
      stub_request(:post, gateway_model.url).to_return(status: 200, body: streamed_answer)
      allow(DistributedMutex).to receive(:synchronize).and_call_original

      ask

      expect(topic.posts.last.user).to eq(agent.user)
      expect(DistributedMutex).to have_received(:synchronize).with(
        "discourse_ai:reply:topic:#{topic.id}",
        any_args,
      ).once
    end

    it "does nothing for a token of a stopped ask" do
      ask
      stale_token = queued_token
      stop
      ask

      allow(DiscourseAi::AiBot::Playground).to receive(:reply_to_post)
      Jobs::WbAskAiLinkReply.new.execute(post_id: question.id, token: stale_token)
      expect(DiscourseAi::AiBot::Playground).not_to have_received(:reply_to_post)
    end
  end

  describe "#stop" do
    before { sign_in(author) }

    it "stops a queued reply itself and frees the post" do
      ask

      events = turn_events { stop }

      expect(response.status).to eq(200)
      expect(events.sole).to include("event" => "stopped", "post_id" => question.id)
      expect(turn).to be_nil
      ask
      expect(response.status).to eq(202)
    end

    it "forwards the stop of a running turn to the gateway with the model key" do
      request_id = SecureRandom.uuid
      running = { "request_id" => request_id, "topic_id" => topic.id, "post_id" => question.id }
      WbAskAiLink::TurnEvents.started(running.merge("user_id" => author.id))
      gateway_stop =
        stub_request(:post, "#{gateway_url}/v1/requests/#{request_id}/stop").with(
          headers: {
            "Authorization" => "Bearer gateway-model-key",
          },
        ).to_return(status: 202)

      stop
      expect(response.status).to eq(202)
      expect(gateway_stop).to have_been_requested

      gateway_stop.to_return(status: 500)
      stop
      expect(response.status).to eq(502)
    end

    it "sends the model key to no host other than the model's own" do
      SiteSetting.wb_ask_ai_link_gateway_url = "https://other.test"
      WbAskAiLink::TurnEvents.started(
        "request_id" => SecureRandom.uuid,
        "topic_id" => topic.id,
        "post_id" => question.id,
        "user_id" => author.id,
      )
      other_host = stub_request(:post, %r{\Ahttps://other\.test/})

      stop
      expect(response.status).to eq(502)
      expect(other_host).not_to have_been_requested
    end

    it "limits how often one user stops" do
      RateLimiter.enable
      ask
      WbAskAiLink::Reply::STOPS_PER_MINUTE.times { stop }

      stop
      expect(response.status).to eq(429)
    end

    it "answers 404 when nothing runs for the post" do
      stop
      expect(response.status).to eq(404)
    end

    it "lets staff stop a reply to someone else's post and refuses other users" do
      expect(author.reload.in_any_groups?(SiteSetting.wb_ask_ai_link_stop_groups_map)).to eq(false)
      get "/session/current.json"
      expect(response.parsed_body.dig("current_user", "wb_ask_ai_link_stops_others")).to eq(false)
      ask

      sign_in(Fabricate(:user))
      stop
      expect(response.status).to eq(403)

      sign_in(Fabricate(:moderator))
      get "/session/current.json"
      expect(response.parsed_body.dig("current_user", "wb_ask_ai_link_stops_others")).to eq(true)
      stop
      expect(response.status).to eq(200)
    end
  end

  describe "#feedback" do
    fab!(:answer) do
      Fabricate(:post, topic:, user: agent.user).tap do |post|
        post.upsert_custom_fields(
          DiscourseAi::AiBot::POST_AI_LLM_MODEL_ID_FIELD => gateway_model.id,
        )
      end
    end

    def feedback(post = answer, comment: "Ответ не про мой контроллер")
      post "/wb-ask-ai-link/posts/#{post.id}/feedback.json", params: { comment: }
    end

    def saved_comment(post = answer)
      post.reload.custom_fields[WbAskAiLink::Feedback::COMMENT_FIELD]
    end

    it "keeps the topic author's comment on the gateway answer for staff only" do
      sign_in(author)
      feedback(comment: "  Ответ не про мой контроллер  ")

      expect(response.status).to eq(204)
      expect(saved_comment).to include(
        "user_id" => author.id,
        "comment" => "Ответ не про мой контроллер",
      )
      get "/t/#{topic.id}.json"
      expect(response.body).not_to include(saved_comment["comment"])
    end

    it "refuses anonymous users, other users and posts that are not gateway answers" do
      feedback
      expect(response.status).to eq(403)

      sign_in(Fabricate(:user))
      feedback
      expect(response.status).to eq(403)

      sign_in(author)
      feedback(question)
      expect(response.status).to eq(403)
      expect(saved_comment).to be_nil
    end

    it "takes a comment of the maximum length and refuses an empty or longer one" do
      sign_in(author)
      longest = "а" * WbAskAiLink::Feedback::MAX_LENGTH
      feedback(comment: longest)
      expect(response.status).to eq(204)

      feedback(comment: "   ")
      expect(response.status).to eq(400)

      feedback(comment: "#{longest}б")
      expect(response.status).to eq(400)
      expect(saved_comment["comment"]).to eq(longest)
    end

    it "marks gateway answers in the post JSON, and no other posts" do
      other_reply =
        Fabricate(:post, topic:, user: agent.user).tap do |post|
          post.upsert_custom_fields(
            DiscourseAi::AiBot::POST_AI_AGENT_ID_FIELD => agent.id,
            DiscourseAi::AiBot::POST_AI_LLM_MODEL_ID_FIELD => Fabricate(:llm_model).id,
          )
        end

      get "/t/#{topic.id}.json"

      marks =
        response.parsed_body["post_stream"]["posts"].to_h do |post|
          [post["id"], post["wb_ask_ai_link_gateway_reply"]]
        end
      expect(marks).to eq(question.id => nil, answer.id => true, other_reply.id => nil)
    end

    it "limits how often one user comments" do
      RateLimiter.enable
      sign_in(author)
      WbAskAiLink::Feedback::PER_MINUTE.times { feedback }

      feedback
      expect(response.status).to eq(429)
    end
  end
end
