import org.http4k.core.*
import org.http4k.routing.*
val app = routes("/called" bind Method.GET to { req: Request ->
    fun inputs() { req.query("page") }
    inputs()
    Response(Status.OK)
})
