require "kemal"

PATH = "/owner's"
get(PATH) do |ctx|
  ctx.params.query["q"] + ctx.params.query.fetch("page", "1")
end

NOTE = %q{get "/ghost" do env.params.query["ghost"] end}
get "/dense" do |env|
  env.params.json["name"] + env.request.headers["X-Key"]
end
env.params.query["outside"]

api = Kemal::Router.new
api.get "/router's" do |request_context|
  request_context.request.cookies["sid"]
end
