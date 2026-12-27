import org.http4k.core.*
import org.http4k.routing.*

val app = routes("/scope" bind Method.GET to { req: Request ->
    fun unused() { req.query("function-ghost") }
    class Local { fun read() { req.header("X-Class-Ghost") } }
    for (req in responses) { req.query("loop-ghost") }
    try { work() } catch (req: Throwable) { req.query("catch-ghost") }
    req.query("page")
    req.header("X-Token")
    Response(Status.OK)
})
