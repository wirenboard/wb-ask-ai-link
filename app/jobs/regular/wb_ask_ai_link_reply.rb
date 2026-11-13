# frozen_string_literal: true

module Jobs
  # Runs the reply the button asked for; a lost turn is reported, not retried.
  class WbAskAiLinkReply < ::Jobs::Base
    sidekiq_options retry: false

    def execute(args)
      WbAskAiLink::Reply.run(
        args[:post_id],
        args[:token],
        continuation: args[:continuation].present?,
      )
    end
  end
end
