package example

import org.http4k.core.*
import org.http4k.core.cookie.cookie
import org.http4k.routing.*

private const val PAGE = "page"

fun find(request: Request): Response {
    val header = "X-${Fields.ID}"
    val page = request.query(PAGE)
    val org = request.header(header)
    return Response(Status.OK)
}

val app = routes(
    "/items" bind Method.GET to ::find,
    "/lookup" bind Method.POST to { req ->
        val key = "user" + "Id"
        val id = req.form(key)
        val sid = req.cookie(Fields.SESSION)
        Response(Status.OK)
    }
)
