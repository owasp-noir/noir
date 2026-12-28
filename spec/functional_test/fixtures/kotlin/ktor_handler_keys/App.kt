package example

import io.ktor.server.application.*
import io.ktor.server.request.*
import io.ktor.server.routing.*

private const val PAGE = "page"

fun Route.items() {
    get("/items") {
        val key: String = PAGE
        val query = call.request.queryParameters
        val item = query[key]
        val org = call.request.header("X-" + Fields.ID)
        val sid = call.request.cookies[Fields.SESSION]
    }
    post("/filter") {
        val prefix = "search"
        val form = call.receiveParameters()
        val term = form["$prefix-term"]
        val page = form.getAll(PAGE)
    }
}
