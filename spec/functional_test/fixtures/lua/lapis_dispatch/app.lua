local lapis = require "lapis"
local respond_to = require("lapis.application").respond_to
local app = lapis.Application()
app . path = [=[/catalog]=]
local example = 'app.path = "/example"'

app:get("", home)
app:get("/dynamic/" .. slug, show)
app:match("list", "/books" .. "/new", respond_to {
  ["HEAD"] = preview;
  GET = function(self)
    local item, POST = load_item(self)
    return { item = item, metadata = { DELETE = POST } }
  end
})
app:match("/archive", respond_to({["OPTIONS"] = options}))

app:match("/changes", capture_errors_json(respond_to { PATCH = save }))

return app
