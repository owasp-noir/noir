package example

import org.http4k.core.*
import org.http4k.core.cookie.cookie
import org.http4k.routing.*

val app = routes(
    "/nested" bind Method.GET to { req ->
        with(req) {
            val page = query("page")
            val id = this.header("X-Id")
            Response(Status.OK)
        }
    },
    "/session" bind Method.GET to { req ->
        val other = Request(Method.GET, "/service")
        req.run {
            val token = other.run { header("X-Out") }
            val session = cookie("session")
            Response(Status.OK)
        }
    }
)
