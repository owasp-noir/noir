class extends lapis.Application
  example = '@path: "/fake"'
  [today: "/today's"]: respond_to {
    GET: => @write "today"
  }
  "/disabled": false
  "/description": "respond_to {GET: =>}"
  "/preview": =>
    text = "respond_to {POST: =>}"
    @write text
