package web

import org.http4k.core.*
import org.http4k.routing.*
import shared /* owner */ . Paths /* rename */ as RouteKeys

val app = routes(
    RouteKeys /* path */ . ITEMS bind Method.GET to { req: Request ->
        val page = req.query(RouteKeys /* key */ . PAGE)
        val key = req.header(RouteKeys . HEADER)
        Response(Status.OK).body(page ?: key ?: "")
    }
)
