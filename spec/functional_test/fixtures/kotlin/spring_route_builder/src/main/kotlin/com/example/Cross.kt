package com.example

import org.springframework.web.servlet.function.RouterFunction
import org.springframework.web.servlet.function.RouterFunctions
import org.springframework.web.servlet.function.ServerResponse

// A plain helper that Config.kt mounts under /cross: never served at /people.
object Groups {
    fun people(h: H): RouterFunction<ServerResponse> = RouterFunctions.route().GET("/people", h::get).build()
}
