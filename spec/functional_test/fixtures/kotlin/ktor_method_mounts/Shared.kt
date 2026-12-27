package web

import io.ktor.server.routing.*

fun Route.shared() {
    handle { call.parameters["page"] }
    get("/fixed") {}
}
