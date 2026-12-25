package api

import io.ktor.server.resources.*
import io.ktor.server.routing.*
import library.*

class Detail
class Other {
    class Root
}

fun Route.otherRoutes() {
    post<Detail> { _ -> }
    post<Other.Root> { _ -> }
}
