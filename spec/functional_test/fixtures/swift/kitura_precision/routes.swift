import Kitura

let router = Kitura.Router()
router.get(#"/it's/:id"#) { incoming, response, next in
    let id = incoming.parameters["id"]
    let q = incoming.queryParameters[#"q"#]
    let token = incoming.headers["X-Token"]
    let session = incoming.cookies["session"]
    next()
}
router.post("body") { incoming, response, next in
    let payload = incoming.read(as: Payload.self)
    next()
}
router.get("inline", handler: { incoming, response, next in
    let q = incoming.queryParameters["q"]
    next()
})

router.get(dynamicPath) { request, response, next in next() }
router.get("prefix" + suffix) { request, response, next in next() }
service.router.get("fake-receiver")
func fetch(_ router: HTTPClient) { router.get("fake-function") }

let api = router
api.get("/filter") { request, response, next in
    let tags = request.queryParametersMultiValues["tag"]
    next()
}
router.get /* separator */ ("/version") { request, response, next in next() }
router.routes.get("/wrong-property")
func fetch(_ label: String = "client: Router") { client.get("/default") }

router.get("/alias") { request, response, next in
    let incoming = request
    let cookies = incoming.cookies
    let headers = response.headers
    let session = cookies["session"]
    let ignored = headers["X-Response"]
    let values = incoming.queryParametersMultiValues
    let tags = values["tag"]
    next()
}
