package example

import io.ktor.http.Parameters
import io.ktor.server.request.*
import io.ktor.server.routing.*

fun Route.inputs() {
    get(Paths.BILLING) {}
    post("/change") {
        var params = call.request.queryParameters
        params["before"]
        params = call.receiveParameters()
        params.get("after")
        params = Parameters.Empty
        params["ghost"]
    }
    get("/" + /* route */ "inputs") {
        val request = call.request
        val params = (request.queryParameters)
        params[("pa" + "ge")]
        request.cookies["sid"]
        request.header(("X-" + "Token"))
        val other = call.request.headers
        listOf(emptyMap<String, String>()).forEach { other -> other["X-Ghost"] }
        other["X-Live"]
    }
}
