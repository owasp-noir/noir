import io.ktor.server.routing.*
fun Route.api() {
    get("/called") {
        fun inputs() { call.parameters["page"] }
        inputs()
    }
}
