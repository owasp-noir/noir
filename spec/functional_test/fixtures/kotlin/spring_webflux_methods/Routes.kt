package example

import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.Configuration
import org.springframework.web.reactive.function.server.*

data class Change(val title: String)

@Configuration
class Endpoints {
    @Bean
    fun routes(h: ChangeHandler) = coRouter {
        GET("/changes", h::handle)
        POST("/changes", h::handle)
    }
}

class ChangeHandler {
    suspend fun handle(req: ServerRequest): ServerResponse {
        val key = req.queryParam("key")
        if (req.method().name() == "POST") {
            val change = req.awaitBody<Change>()
            return ServerResponse.ok().bodyValueAndAwait(change)
        }
        return ServerResponse.ok().bodyValueAndAwait(key)
    }
}
