# frozen_string_literal: true

module ::WbAskAiLink
  class Engine < ::Rails::Engine
    engine_name PLUGIN_NAME
    isolate_namespace WbAskAiLink
    config.autoload_paths << File.join(config.root, "lib")
  end
end
