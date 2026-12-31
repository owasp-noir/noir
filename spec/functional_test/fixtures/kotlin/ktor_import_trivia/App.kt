package web

import io.ktor.server.application.*
import io.ktor.server.request.*
import io.ktor.server.routing.*
import shared /* owner */ . Paths /* rename */ as RouteKeys

fun Application.module() {
    routing {
        get(RouteKeys /* path */ . ITEMS) {
            call.request.queryParameters[RouteKeys /* key */ . PAGE]
            call.request.header(RouteKeys . HEADER)
        }
    }
}
