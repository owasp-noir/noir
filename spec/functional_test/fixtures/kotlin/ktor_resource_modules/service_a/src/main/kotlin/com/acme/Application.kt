package com.acme

import io.ktor.resources.Resource
import io.ktor.server.routing.get
import io.ktor.server.routing.routing

fun applicationRoutes() {
    routing {
        get<Status> { }
    }
}
