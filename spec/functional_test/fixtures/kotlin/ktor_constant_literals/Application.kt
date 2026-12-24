package com.example

import io.ktor.server.application.*
import io.ktor.server.response.*
import io.ktor.server.routing.*

const val GUIDE = """
const val API = "/ghost"
"""
const val API = "/live"

fun Application.configureRouting() {
    routing {
        route(API) {
            get("/items") {
                call.respondText("ok")
            }
        }
        println("${run { val TEMPLATE = "/template"; get(TEMPLATE) {} }}")
    }
}
