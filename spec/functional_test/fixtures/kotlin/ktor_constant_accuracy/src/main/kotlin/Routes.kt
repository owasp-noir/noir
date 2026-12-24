package example

import io.ktor.server.routing.*
import com.constants.ApiRoot as JavaPaths

fun Route.api() {
    get(JavaPaths.PUBLIC) {}
    get(com.other.JavaPaths.ADMIN) {}
    get(Paths.RAW) {}
    get(Paths.JOINED) {}
    get(Paths.QUOTED) {}
    get(Paths.DYNAMIC) {}
    get("/scopes") {
        val input = call.request.headers
        run {
            val input = mapOf("local" to "value")
            input["X-Phantom"]
        }
        input["X-Token"]
        input.get("X-Token")
    }
    get("/shadow-read") {
        val headers = call.request.headers
        run {
            val headers = headers["X-Read"]
            println(headers)
        }
    }
}
