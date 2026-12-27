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

func register(_ router: Router<BasicRequestContext>) {
    let api = router.group("api").addMiddleware { Auth() }
    api.get("tags") { request, ctx in
        let tags = request.uri.queryParameters.getAll("tag")
        let page = try request.uri.queryParameters.require("page", as: Int.self)
        return "ok"
    }
    router.get("fields") { request, ctx in
        let token = request.headers[.authorization]
        for request in client.requests { log(request.headers["X-Other"]) }
        return "ok"
    }
    router.routes.get("wrong-property")
    router.addMiddleware(other).get("unknown-chain")
}

func aliases(_ router: Router<BasicRequestContext>) {
    router.get("alias/:id") { incoming, context in
        let params = context.parameters
        let url = incoming.uri
        let q = url.queryParameters
        let id = try params.require("id")
        let tags = q.getAll("tag")
        let eTag = incoming.headers[.ifMatch]
        return "ok"
    }
}
