package web

import io.ktor.http.HttpMethod
import io.ktor.server.routing.*

fun Route.api() {
    route("/read") { method(HttpMethod.Get) { bridge() } }
    route("/write") { method(HttpMethod.Post) { bridge() } }
}
