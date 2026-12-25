package sample

import io.ktor.server.application.*
import io.ktor.server.routing.*
import groups.group
import groups.section as resourceGroup
import groups.annotated

private const val USERS = "/users"
private fun dynamicPath() = System.getenv("OPTIONAL_PATH") ?: "/fallback"

fun Application.configureRoutes() {
    routing {
        route("/api") {
            group(USERS) {
                get { }
                post { }
            }
            resourceGroup("$USERS/{id}") {
                delete { }
                get("/status") { }
            }
            annotated("/label") { patch("/settings") { } }
            group(dynamicPath(), "/description") { put { } }
        }
    }
}
