import org.http4k.core.*
import org.http4k.core.cookie.cookie
import org.http4k.routing.*

fun submit(input: Request): Response {
    val user = input.cookie("sid")
    val token = input.header("X-Token")
    val payload = input.bodyString()
    return Response(Status.OK)
}

val app = routes(
    "/submit" bind Method.POST to ::submit,
    "/search" bind Method.GET to { req ->
        val tags = req.queries("tag")
        val session = req.cookie("sid")
        Response(Status.OK)
    }
)
