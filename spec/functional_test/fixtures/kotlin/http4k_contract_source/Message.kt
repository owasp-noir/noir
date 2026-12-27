package demo

import org.http4k.contract.*
import org.http4k.core.*
import org.http4k.core.cookie.cookie

fun message() = "/message" meta {
    summary = "Read message"
} bindContract Method.GET to { req: Request ->
    val key = req.cookie("session")
    Response(Status.OK)
}
