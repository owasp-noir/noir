import Vapor

func routes(_ app: Application) {
    app.get("it's", "a\u{62}") { incoming in
        let q = try incoming.query.get(String.self, at: #"q"#)
        let token = incoming.headers.first(name: "X-Token")
        return "ok"
    }
    app.on(/* method */ .TRACE, "trace") { req in "ok" }
    app.webSocket("socket", onUpgrade: { incoming, socket in
        let token = incoming.headers["Authorization"]
        socket.send("ready")
    })
    app.get("inline", use: { incoming in incoming.cookies["session"] })
    let api = app.grouped("api")
    api.post("body") { incoming in incoming.content.decode(Payload.self) }

    app.get(dynamicPath) { req in "unknown" }
    app.get("prefix" + suffix) { req in "unknown" }
    service.app.get("fake-receiver")
    app.unrelated("other").get("fake-result")
    do { let app = HTTPClient(); app.get("fake-client") }
}

func fetch(_ app: HTTPClient) { app.get("fake-function") }

extension RoutesBuilder {
    func register() { self.get("extension") { req in "ok" } }
}
struct Client {
    func fetch() { self.get("fake-self") }
}

func configure() async throws {
    let app = try await Application.make(.detect())
    app.get("async") { req in "ok" }
}

extension Application {
    func register() {
        self.routes.get("public") { _ in "ok" }
        let api = self.grouped("v3")
        let routes = api
        routes.get([.constant("users"), .parameter("id")]) { req in
            let id = try req.parameters.require("id", as: UUID.self)
            let token = req.headers.first(name: .authorization)
            return "ok"
        }
        self.get(.constant("docs"), .anything) { _ in "ok" }
        self.get("static/:name".pathComponents) { _ in "ok" }
        self.get(.parameter(dynamicName)) { _ in "unknown" }
        self.get(selected.pathComponents) { _ in "unknown" }
    }
}

func groups(_ app: Application) {
    app.grouped(PathComponent.parameter(dynamicName)).get("unresolved") { _ in "unknown" }
    app.grouped(PathComponent.constant("x" + suffix)).get("partial") { _ in "unknown" }
    let pattern = /app.get("regex")/
    app.group("items") {
        $0.get("list") { req in
            clients.map { $0.get("outgoing") }
            if let req = client.request {
                log(req.query["shadow"])
            }
            return req.query["page"]
        }
    }
}

func fetch(_ config: (app: Application, value: Int)) { app.get("tuple") }

func registerAliases(_ app: Application) {
    let endpoints = app /* accessor */ .routes
    endpoints.post("details") { req in
        let input = req
        let name = try input.content.get(String.self, at: ["name"])
        let token = input.headers.bearerAuthorization?.token
        return "ok"
    }
    app.get("filters") { req in
        let query = req.query
        let region = query["region"]
        req.headers["X-Local"] = ["local"]
        let trace = req.headers.contains(name: "X-Trace")
        return "ok"
    }
    do {
        let app: Client = sharedClient
        app.get("outbound")
    }
}

func signatures(_ app: Application) {
    let pattern = /* example */ /app.get("sample")/
    app.get("status", use: status(_:))
    app.get("report") { (incoming: Request) async throws(ReportError) -> String in
        let lang = incoming.headers.first(name: HTTPHeaders /* qualifier */ .Name.contentLanguage)
        return incoming.query["report"] ?? ""
    }
}

func status(_ request: Request) -> String {
    return request.query["view"] ?? ""
}
