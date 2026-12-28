package example

import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.Configuration
import org.springframework.web.reactive.function.server.*

private const val BASE = "/api"

@Configuration
class Paths {
    @Bean
    fun routes(h: Handler) = router {
        val unused = GET("/unused")
        val docs = """GET("/sample")"""
        BASE.nest {
            "/v1".nest { GET("/items", h::all); POST("/items", h::save) }
            GET(
                "/info", h::info
            )
        }
        GET("/health") {
            val local = GET("/local")
            ServerResponse.ok().build()
        }
    }
}

interface Handler {
    fun all(req: ServerRequest): reactor.core.publisher.Mono<ServerResponse>
    fun save(req: ServerRequest): reactor.core.publisher.Mono<ServerResponse>
    fun info(req: ServerRequest): reactor.core.publisher.Mono<ServerResponse>
}
