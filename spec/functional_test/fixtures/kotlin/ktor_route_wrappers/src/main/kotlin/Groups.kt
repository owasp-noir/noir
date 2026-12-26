package groups

import io.ktor.server.routing.*

fun Route.group(path: String, label: String = "", block: Route.() -> Unit) {
    route(path) {
        block()
    }
}

fun Route.section(path: String, block: Route.() -> Unit) {
    group(path, "section") {
        block()
    }
}

// This label is unrelated to routing.
fun Route.annotated(label: String, block: Route.() -> Unit) {
    block()
}

typealias Handler = suspend (io.ktor.server.application.ApplicationCall) -> Unit

fun Route.serve(path: String, block: Handler): Route {
    return route(path) {
        get {
            call.request.headers["X-Group"]
            block(call)
        }
        post { block(call) }
    }
}
