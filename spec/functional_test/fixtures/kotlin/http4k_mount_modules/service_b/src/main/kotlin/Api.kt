package service.b

import org.http4k.core.Method.GET
import org.http4k.core.Response
import org.http4k.core.Status
import org.http4k.routing.bind
import org.http4k.routing.routes

val app = routes("/api-b" bind userRoutes)

val userRoutes = routes("/b" bind GET to { Response(Status.OK) })
