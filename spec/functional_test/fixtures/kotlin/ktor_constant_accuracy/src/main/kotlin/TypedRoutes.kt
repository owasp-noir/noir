package example

import io.ktor.server.resources.*
import io.ktor.server.routing.Route

fun Route . typedRoutes() {
    get<Typed> {}
}
