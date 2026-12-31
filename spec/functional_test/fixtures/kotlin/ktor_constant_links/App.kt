package web

import io.ktor.server.application.*
import io.ktor.server.routing.*
import derived.Derived

fun Application.module() {
    routing {
        get(Derived.LIST) {}
        post(Derived.CREATE) {}
    }
}
