package example

import org.http4k.core.*
import org.http4k.core.cookie.cookie
import org.http4k.routing.*

val outbound = Request(Method.GET, "/remote")

val app = routes(
    "/send" bind Method.POST to { req ->
        fun inspect(req: Request) = req.header("X-Out")
        inspect(outbound)
        val debug = { req.bodyString() }
        val token = req.header("X-Token")
        Response(Status.OK)
    },
    "/lookup" bind Method.GET to { req ->
        val copy = req
        fun inspect(input: Request) = input.query("lookup")
        inspect(copy)
        val read = { req.header("X-Tag") }
        read()
        Response(Status.OK)
    }
)
