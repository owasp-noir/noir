package example

import org.springframework.web.reactive.function.server.*

class LookupHandler {
    suspend fun lookup(input: ServerRequest) =
        ServerResponse.ok().bodyValueAndAwait(input.queryParam("code"))
}
