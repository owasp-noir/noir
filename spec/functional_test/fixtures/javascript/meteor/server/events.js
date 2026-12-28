if (Meteor.isServer) {
  Meteor.methods({ ping() { return "pong" } })
}

if (Meteor.isClient) {
  Meteor.methods({ local() {} })
}

Meteor.call("unregistered")
Meteor.subscribe("missing")
WebApp.handlers.post("/api/tasks", (request, response) => {
  response.json(request.body.name)
})
