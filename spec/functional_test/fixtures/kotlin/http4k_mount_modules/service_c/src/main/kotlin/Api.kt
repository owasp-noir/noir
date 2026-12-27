package service.c

import org.http4k.core.*
import org.http4k.routing.*

val userRoutes = routes("/c" bind Method.GET to { Response(Status.OK) })
