package web

import io.ktor.http.HttpMethod
import io.ktor.http.HttpMethod.Companion as Verbs
import io.ktor.http.HttpMethod.Companion.Get as GET
import io.ktor.http.HttpMethod.Companion.Head as head
import io.ktor.server.routing.*
import io.ktor.server.http.content.*
import io.ktor.server.request.*

const val path = "/label-ghost"
const val ROOT = "/static"
const val HEAD = "/method-word"

fun Route.api() {
    get(path = "/named") {}
    staticResources(basePackage = "public", remotePath = "/assets")
    staticResources(ROOT + "/docs", "docs")
    staticResources(remotePath = loadPath(), basePackage = "hidden-package")

    route("/trace", HttpMethod.Trace) { handle {} }
    route("/tunnel", HttpMethod.Connect) { handle {} }
    route("/items") {
        method(HttpMethod.Get) {
            handle { call.parameters["page"] }
            route("/detail") { handle { call.request.header("X-Detail") } }
        }
    }

    get("/scopes") {
        fun unused() { call.parameters["function-ghost"] }
        class Local { fun read() { call.parameters["class-ghost"] } }
        for (call in entries) { call.parameters["loop-ghost"] }
        try { work() } catch (call: Throwable) { call.parameters["catch-ghost"] }
        val it = call.parameters
        entries.forEach { it["implicit-ghost"] }
        call.parameters.let { p -> p["page"] }
        call.request.headers.also { it["X-Token"] }
        with(call.request) { cookies["sid"] }
        call.request.run { queryParameters["q"] }
    }

    post("/json-parameters") { call.receive<models.Parameters>() }
    route("/method-alias") { method(GET) { handle {} } }
    route("/lower-method") { method(head) { handle {} } }
    route("/companion", HttpMethod.Companion.Get) { handle {} }
    route("/companion-alias") { method(Verbs.Put) { handle {} } }
    route(HEAD) { handle {} }

    route("/uncertain") { resource<Missing> { get {} } }
    method(configuredMethod) { get("/unknown-method") {} }
}
