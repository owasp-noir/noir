import Hummingbird

func routes(_ router: Router<BasicRequestContext>) {
    router.get(#"/it's/{id}"#) { incoming, ctx in
        let id = ctx.parameters.require("id", as: UUID.self)
        let q = incoming.uri.queryParameters.get("q")
        let token = incoming.headers["X-Token"]
        return "ok"
    }
    router.on("verbs", method: [.GET, .POST]) { _, _ in "ok" }
    router.post("body") { incoming, context in
        incoming.decode(as: Payload.self, context: context)
    }
    router.get("inline", use: { incoming, context in incoming.cookies["session"] })

    router.on("fake-method", method: config.GET) { _, _ in "unknown" }
    router.get(dynamicPath) { _, _ in "unknown" }
    other.router.get("fake-receiver")
    router.group(dynamicPath).get("fake-group") { _, _ in "unknown" }
}
