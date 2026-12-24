require "kemal"

namespace "/api" do
  get(
    "/wrapped"
  ) do |env|
    env.params.query["q"]
  end
end

get "/outside" do
  "ok"
end
