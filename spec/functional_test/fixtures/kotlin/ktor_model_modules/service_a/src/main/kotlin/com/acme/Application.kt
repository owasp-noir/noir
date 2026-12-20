package com.acme

import io.ktor.server.request.receive
import io.ktor.server.routing.post
import io.ktor.server.routing.routing

fun applicationRoutes() {
    routing {
        post("/service-a") {
            call.receive<SharedPayload>()
        }
    }
}
