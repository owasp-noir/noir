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
