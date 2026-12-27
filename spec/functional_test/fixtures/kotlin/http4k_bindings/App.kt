import org.http4k.core.*
import org.http4k.core.Method.GET as Fetch
import org.http4k.routing.*

val handler: HttpHandler = { Response(Status.OK) }
val app = routes(
    "/public" bind (routes("/ping" bind Fetch to handler)),
    ("/save" bind (Method.POST)) to handler,
    System.getenv("ROOT") bind routes("/relative" bind Method.GET to handler),
    "/live" bind Method.GET to handler
)
