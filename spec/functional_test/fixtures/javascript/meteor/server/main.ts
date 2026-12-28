import { Meteor as App } from "meteor/meteor"
import { WebApp as Http } from "meteor/webapp"

function lookup(id: string) {
  return id
}

const methods = {
  async "orders.find"(orderId: string) {
    return lookup(orderId)
  },
  add: (title: string, count = 1) => ({ title, count }),
  lookup,
}

App.methods(methods)
App.publish("orders", function (owner: string) {
  return Orders.find({ owner })
})

App.startup(() => {
  Http.handlers.get("/api/orders/:id", (req, res) => {
    res.json({ view: req.query.view })
  })
})
Http.connectHandlers.use("/ready", (req, res) => res.end("ok"))
