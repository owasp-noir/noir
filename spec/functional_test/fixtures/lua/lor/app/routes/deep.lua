local lor = require("lor.index")
local deepRouter = lor:Router()

deepRouter:get("/health", function(req, res, next)
    res:send("ok")
end)

return deepRouter
