package service.a

import org.http4k.core.Method.GET
import org.http4k.core.Response
import org.http4k.core.Status
import org.http4k.routing.bind
import org.http4k.routing.routes

val app = routes("/api-a" bind userRoutes)

val userRoutes = routes("/a" bind GET to { Response(Status.OK) })
