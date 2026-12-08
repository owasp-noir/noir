require "rails"
require "action_controller/railtie"

module Catalog
  class Application < Rails::Application
    config.load_defaults 7.2
    config.root = File.expand_path("..", __dir__)
    config.secret_key_base = "runtime-reference"
  end
end
