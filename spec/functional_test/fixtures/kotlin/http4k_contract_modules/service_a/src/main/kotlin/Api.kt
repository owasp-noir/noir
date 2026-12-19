package service.a

import org.http4k.contract.ContractRoute
import org.http4k.contract.contract
import org.http4k.contract.meta
import org.http4k.core.Method.GET
import org.http4k.core.Response
import org.http4k.core.Status
import org.http4k.routing.bind
import org.http4k.routing.routes

fun healthContract(): ContractRoute {
    return "/health-a" meta {
        summary = "Service A health"
    } bindContract GET to { Response(Status.OK) }
}

val app = routes(
    "/api-a" bind routes(
        contract {
            descriptionPath = "/api-docs"
            routes += healthContract()
        }
    )
)
