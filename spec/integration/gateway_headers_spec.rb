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
    allow(WbAskAiLink::Reply).to receive(:sleep)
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

  describe "files moved to a staff whisper" do
    fab!(:stranger, :user)

    before { SiteSetting.authorized_extensions = "zip" }

    def upload_of(user, uploaders: [])
      Fabricate(:upload, user:, uploaders:, extension: "zip", original_filename: "diag.zip")
    end

    # The whisper as discourse-file-attachment-whisper posts it.
    def move(*uploads, topic: question.topic, user: Discourse.system_user, whisper: true)
      links =
        uploads.map { |upload| "<a class=\"attachment\" href=\"#{upload.short_path}\">diag</a>" }
      PostCreator.create!(
        user,
        topic_id: topic.id,
        post_type: Post.types[whisper ? :whisper : :regular],
        raw: "Link #1<br>#{links.join("<br><br>")}<br><br>",
        whisper:,
        skip_validations: true,
      )
    end

    def sent_headers
      captured = nil
      stub_request(:post, gateway_model.url)
        .with { |request| captured = request.headers }
        .to_return(status: 200, body: streamed_answer)
      DiscourseAi::AiBot::Playground.reply_to_post(post: question, agent_id: agent.id)
      captured
    end

    def sent_attachments
      sent_headers["X-Ask-Ai-Attachments"]
    end

    def names(*uploads)
      uploads.map { |upload| File.basename(upload.short_path) }.join(",")
    end

    it "sends the files of the users the gateway may read, in topic order" do
      first, second, third = Array.new(3) { upload_of(author) }
      move(first, second)
      move(upload_of(stranger), third)
      move(first)

      expect(sent_attachments).to eq(names(second, third, first))
    end

    it "sends the files of an engineer from the context groups" do
      engineer = Fabricate(:user)
      SiteSetting.wb_ask_ai_link_context_groups =
        Fabricate(:group).tap { |group| group.add(engineer) }.id.to_s
      Fabricate(:post, topic: question.topic, user: engineer)
      upload = upload_of(engineer)
      move(upload)

      expect(sent_attachments).to eq(names(upload))
    end

    it "sends a file another user had uploaded before" do
      upload = upload_of(stranger, uploaders: [author])
      move(upload)

      expect(sent_attachments).to eq(names(upload))
    end

    it "sends a file that only the upload itself links to its owner" do
      upload = upload_of(author)
      UserUpload.where(upload:).delete_all
      move(upload)

      expect(sent_attachments).to eq(names(upload))
    end

    it "keeps the turn headers when the files cannot be found" do
      allow(WbAskAiLink::Turn).to receive(:moved_attachments).and_raise(
        ActiveRecord::StatementInvalid,
      )

      expect(sent_headers).to include("X-Ask-Ai-Post-Id" => question.id.to_s)
      expect(sent_headers).not_to include("X-Ask-Ai-Attachments")
    end

    it "takes neither other posts nor other topics nor a deleted whisper" do
      move(upload_of(author), whisper: false)
      move(upload_of(author), user: Fabricate(:admin))
      move(upload_of(author), topic: Fabricate(:post, user: author).topic)
      PostDestroyer.new(Discourse.system_user, move(upload_of(author)), context: "spec").destroy

      expect(sent_attachments).to be_nil
    end

    it "takes no files of a user named as the bot label" do
      label_user = Fabricate(:user, username: WbAskAiLink::Turn::BOT_USERNAME_LABEL)
      move(upload_of(label_user))

      expect(sent_attachments).to be_nil
    end

    it "keeps the last files within the limit" do
      stub_const(WbAskAiLink::Turn, "MAX_ATTACHMENTS", 2) do
        first, second, third = Array.new(3) { upload_of(author) }
        move(first, second, third)

        expect(sent_attachments).to eq(names(second, third))
      end
    end

    it "keeps the names of the files out of the Discourse AI log" do
      upload = upload_of(author)
      move(upload)

      expect(sent_attachments).to eq(names(upload))
      expect(AiApiAuditLog.last.attributes.to_json).not_to include(upload.base62_sha1)
    end
  end

  it "sends nothing and posts no reply for a caller without consent" do
    SiteSetting.wb_ask_ai_link_consent_group = Fabricate(:group).id.to_s
    gateway = stub_request(:post, gateway_model.url).to_return(status: 200, body: streamed_answer)

    expect {
      DiscourseAi::AiBot::Playground.reply_to_post(post: question, agent_id: agent.id)
    }.not_to change { Post.count }
    expect(gateway).not_to have_been_requested
  end

  describe "a new post" do
    before { freeze_time }

    def reply_after(age, &during_pause)
      question.update!(created_at: age.ago)
      allow(WbAskAiLink::Reply).to receive(:sleep, &during_pause)
      gateway = stub_request(:post, gateway_model.url).to_return(status: 200, body: streamed_answer)
      DiscourseAi::AiBot::Playground.reply_to_post(post: question, agent_id: agent.id)
      gateway
    end

    it "is answered as other plugins left it five seconds after its creation" do
      rewritten = "Архив перенесён в заметку для сотрудников"
      gateway = reply_after(2.seconds) { Post.find(question.id).update!(raw: rewritten) }

      expect(WbAskAiLink::Reply).to have_received(:sleep).with(3.0)
      expect(gateway.with(body: /#{rewritten}/)).to have_been_requested
      expect(question.topic.posts.last.raw).to eq("Ответ шлюза")
    end

    it "is answered at once when it is older" do
      expect(reply_after(5.seconds)).to have_been_requested
      expect(WbAskAiLink::Reply).not_to have_received(:sleep)
    end

    it "gets neither an answer nor an error when it or its topic is deleted meanwhile" do
      gateway = reply_after(1.second) { Post.find(question.id).trash! }
      expect(gateway).not_to have_been_requested

      Post.with_deleted.find(question.id).recover!
      gateway = reply_after(1.second) { Topic.find(question.topic_id).trash! }
      expect(gateway).not_to have_been_requested
      expect(Post.where(user_id: agent.user_id).pluck(:raw)).to be_empty
    end

    it "gets neither when its author deletes it meanwhile" do
      gateway = reply_after(1.second) { PostDestroyer.new(author, Post.find(question.id)).destroy }
      expect(question.user_deleted).to eq(true)
      expect(gateway).not_to have_been_requested
      expect(Post.where(user_id: agent.user_id).pluck(:raw)).to be_empty
    end

    it "gets neither when it is deleted while its reply waits for another one in the topic" do
      allow(DiscourseAi::AiBot::ReplyLock).to receive(
        :synchronize,
      ).and_wrap_original do |original, key, &reply|
        Post.find_by(id: question.id)&.trash!
        original.call(key, &reply)
      end

      expect(reply_after(1.minute)).not_to have_been_requested
      expect(Post.where(user_id: agent.user_id).pluck(:raw)).to be_empty
    end
  end

  describe "turn events" do
    def turn_events(&block)
      channel = WbAskAiLink::TurnEvents.channel(question.topic_id)
      MessageBus.track_publish(channel, &block).map(&:data)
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

    it "keeps the answer when another user retries it after the author's withdrawal" do
      agent.update!(allowed_group_ids: [Group::AUTO_GROUPS[:everyone]])
      SiteSetting.ai_bot_allowed_groups = Group::AUTO_GROUPS[:everyone].to_s
      gateway = stub_request(:post, gateway_model.url).to_return(body: streamed_answer)
      DiscourseAi::AiBot::Playground.reply_to_post(post: question, agent_id: agent.id)
      SiteSetting.wb_ask_ai_link_consent_group = Fabricate(:group).id.to_s
      admin = Fabricate(:admin).tap { |user| WbAskAiLink::Consent.give!(user) }

      Jobs::CreateAiReply.new.execute(
        post_id: question.id,
        bot_user_id: agent.user_id,
        agent_id: agent.id,
        authorization_user_id: author.id,
        visibility_user_id: admin.id,
        reply_post_id: question.topic.posts.last.id,
      )
      expect(gateway).to have_been_requested.once
    end

    it "publishes answered in a private message for the latest turn" do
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
        MessageBus
          .track_publish(WbAskAiLink::TurnEvents.channel(private_topic.id)) do
            DiscourseAi::AiBot::Playground.reply_to_post(post: private_question, agent_id: agent.id)
          end
          .map(&:data)

      reply = private_topic.posts.last
      expect(events.map { |event| event["event"] }).to eq(%w[started answered])
      expect(events.last).to include("post_id" => private_question.id, "reply_post_id" => reply.id)
      expect(reply.raw).to include("Ответ шлюза")
    end

    it "publishes no answered for a reply of another agent" do
      other_agent = Fabricate(:ai_agent, default_llm: gateway_model).tap(&:ensure_user!)
      WbAskAiLink::TurnEvents.started(
        "request_id" => SecureRandom.uuid,
        "topic_id" => question.topic_id,
        "post_id" => question.id,
        "user_id" => author.id,
      )

      events =
        turn_events do
          PostCreator.create!(
            other_agent.user,
            topic_id: question.topic_id,
            raw: "Ответ другого агента",
            custom_fields: {
              DiscourseAi::AiBot::POST_AI_AGENT_ID_FIELD => other_agent.id,
            },
          )
        end

      expect(events).to be_empty
      expect(WbAskAiLink::TurnEvents.active_turns(question.topic_id).size).to eq(1)
    end
  end
end
