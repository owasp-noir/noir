package com.example

import org.springframework.web.servlet.function.RouterFunction
import org.springframework.web.servlet.function.RouterFunctions
import org.springframework.web.servlet.function.ServerResponse

class Handler {
    fun get() = ServerResponse.ok().build()
}

object RouteHelpers {
    fun orphaned(handler: Handler): RouterFunction<ServerResponse> =
        RouterFunctions.route().GET("/orphan", handler::get).build()
}
