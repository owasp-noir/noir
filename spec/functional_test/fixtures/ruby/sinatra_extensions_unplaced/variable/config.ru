require_relative "app"

use FirstApp
{ "/looped" => LoopApp }.each { |path, app| map(path) { run app } }
map "/assigned" do
  app = LocalApp
  run app
end
run ->(env) { [404, {}, []] }
