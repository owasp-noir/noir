package example

import io.ktor.server.application.*
import io.ktor.server.request.*
import io.ktor.server.routing.*

private const val PREVIEW = "preview"

fun Route.reports() {
    get("/reports") {
        val query = call.request.queryParameters
        val enabled = query.contains(PREVIEW)
        val trace = "X-Trace" in call.request.headers
    }
    post("/feedback") {
        val form = call.receiveParameters()
        val key = "note"
        val missing = key !in form
        val verified = "X-Org" in call.request.headers
    }
}
