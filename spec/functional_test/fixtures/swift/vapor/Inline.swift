import Vapor

func registerInline(_ app: Application) {
    app.group("staff") { r in r.get("one") { req in req.query["q"] }; r.post("two") { req in req.headers["Trace"].first } }
}
