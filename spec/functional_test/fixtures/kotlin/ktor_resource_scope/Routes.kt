package api

import catalog.*
import io.ktor.server.resources.*
import io.ktor.server.routing.*
import library.Books as Titles
import library.Paths as P
import library.Root

fun Route.libraryRoutes() {
    get<Root> {}
    get<Titles.Detail> {}
    get<Search> {}
    // Keep interpolated constants visible alongside comments.
    get("${P.PREFIX}/health") {}
}
