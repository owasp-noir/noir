package example

import org.http4k.core.Method.GET
import org.http4k.core.Request
import org.http4k.core.Response
import org.http4k.core.Status.OK
import org.http4k.routing.bind
import org.http4k.routing.routes

val app = routes(
    Paths.USERS bind GET to { Response(OK) },
    "/health" bind GET to { req: Request ->
        req.query("page")
        req.header("X-Write", "injected")
        Response(OK)
    },
    Paths.RAW bind GET to { Response(OK) },
    Paths.QUOTED bind GET to { Response(OK) },
    Paths.DYNAMIC bind GET to { Response(OK) },
    Paths.TRANSFORMED bind GET to { Response(OK) }
)
