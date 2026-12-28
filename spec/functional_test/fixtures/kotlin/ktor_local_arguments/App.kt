package example

import io.ktor.server.application.*
import io.ktor.server.request.*
import io.ktor.server.routing.*

class Client(val parameters: Map<String, String>)

fun Route.account(client: Client) {
    get("/account") {
        fun inspect(call: Client) = call.parameters["outbound"]
        inspect(client)
        val debug = { call.request.header("X-Debug") }
        val user = call.parameters["user"]
    }
    get("/activity") {
        fun log(input: ApplicationCall) = println(input.request.header("X-Action"))
        log(call)
        val item = "activity"
        val read = { call.parameters[item] }
        read()
    }
}
