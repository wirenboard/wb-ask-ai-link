# frozen_string_literal: true

module ::WbAskAiLink
  # The button, the stop and the rating comment, addressed by a post.
  class PostsController < ::ApplicationController
    requires_plugin PLUGIN_NAME
    requires_login

    def ask
      post = find_post
      error = Reply.button_error(post, current_user)
      if error
        return(
          render_error(error, 403, error == "consent_required" ? { consent_required: true } : nil)
        )
      end

      if Reply.ask(post) == :already
        render json: success_json.merge(already: true)
      else
        render json: success_json.merge(already: false), status: :accepted
      end
    end

    def stop
      post = find_post
      raise Discourse::InvalidAccess if !Reply.can_stop?(post, current_user)

      RateLimiter.new(
        current_user,
        "wb_ask_ai_link_stop",
        Reply::STOPS_PER_MINUTE,
        1.minute,
      ).performed!

      case Reply.stop(post)
      when :stopped
        render json: success_json
      when :forwarded
        render json: success_json, status: :accepted
      when :failed
        render_error("stop_failed", 502)
      else
        render_error("nothing_to_stop", 404)
      end
    end

    def feedback
      post = find_post
      raise Discourse::InvalidAccess if !Feedback.allowed?(post, current_user)

      comment = params.require(:comment).to_s.strip
      if comment.empty? || comment.length > Feedback::MAX_LENGTH
        raise Discourse::InvalidParameters.new(:comment)
      end

      RateLimiter.new(
        current_user,
        "wb_ask_ai_link_feedback",
        Feedback::PER_MINUTE,
        1.minute,
      ).performed!

      Feedback.save!(post, current_user, comment)
      head :no_content
    end

    private

    def find_post
      post = Post.includes(:topic).find_by(id: params[:post_id])
      raise Discourse::NotFound if post.blank? || !guardian.can_see?(post)

      post
    end

    def render_error(key, status, extras = nil)
      render_json_error(I18n.t("wb_ask_ai_link.errors.#{key}"), status:, extras:)
    end
  end
end
