package example

import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.Configuration
import org.springframework.web.reactive.function.server.*

@Configuration
class Lookup {
    @Bean
    fun routes() = coRouter {
        GET("/sizes") { req ->
            val sizes = req.let {
                it.queryParams().getOrElse("size") { it.headers().header("X-Size") }
            }
            ServerResponse.ok().bodyValueAndAwait(sizes)
        }
        GET("/sort") { req ->
            val values = with(req, { queryParams().getFirst("sort") })
            val order = req.run({ headers().firstHeader("X-Order") })
            ServerResponse.ok().bodyValueAndAwait(listOf(values, order))
        }
    }
}
