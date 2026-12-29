local lor = require("lor.index")
local router = require("app.router")

local app = lor()

-- direct route on the application object
app:get("/", function(req, res, next)
    res:send("home")
end)

-- in-file router mount: apiRouter is a local lor:Router() mounted under /api
local apiRouter = lor:Router()
apiRouter:get([=[/ping]=], function(req, res, next)
    res:send("pong")
end)
app:use("/api", apiRouter())

-- cross-file business routers
router(app)

local doc = [=[app:get("/not-a-call", example)]=]
app:get(
    "/wrapped",
    function(req, res) res:send(doc) end
)

local framework = require "lor.index"
local books = framework:Router()
books:get("/list", function(request, res)
    request.query["changed"] = 1
    local example = ctx . request.query.hidden
    local sort = request["query"]["sort-by"]
    local title = request.body[ -- a non-ASCII key
        "제목"]
    if request.query.page == nil then return end
    res:json({sort, title, request.query["page"]})
end)
apiRouter:use("/books", books())
books:get("/dynamic/" .. slug, handler)

app:run()
