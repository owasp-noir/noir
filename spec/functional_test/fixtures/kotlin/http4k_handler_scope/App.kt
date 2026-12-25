package example

import org.http4k.core.Method.GET
import org.http4k.core.Request
import org.http4k.core.Response
import org.http4k.core.Status.OK
import org.http4k.routing.bind
import org.http4k.routing.routes

val app = routes(
    "/search" bind GET to { input: Request ->
        val response = Response(OK)
        response.header("Location")
        response.bodyString()
        val alias = input
        listOf(response).map { input -> input.header("X-Output") }
        alias.query(("te" + /* field */ "rm"))
        response
    },
    "/events" /* stream */ bind GET to { req: Request ->
        req.header("Last-Event-ID")
        Response(OK)
    },
    "/implicit" bind GET to {
        listOf(Response(OK)).map { it.header("X-Output") }
        it.query("page")
        Response(OK)
    }
)
