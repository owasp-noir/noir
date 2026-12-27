package demo

import org.http4k.contract.*
import org.http4k.core.*
import org.http4k.core.Method.*
import org.http4k.routing.*

const val ROOT = "/schema"

fun statusRoute() = "/health" meta {
    summary = "Check status"
} bindContract GET to { _: Request -> Response(Status.OK) }

fun unusedRoute() = "/unused" meta {
    summary = "Not registered"
} bindContract GET to { _: Request -> Response(Status.OK) }

val api = contract {
    // descriptionPath = "/old"
    val example = """routes += unusedRoute()"""
    descriptionPath = ROOT + "/openapi.json"
    routes /* public */ += (statusRoute())
    routes += "/find" meta {
        summary = "Search"
    } bindContract POST to { req: Request -> Response(Status.OK).body(req.query("q") ?: "") }
}

val app = routes("/v1" bind api, "/v2" bind api)
