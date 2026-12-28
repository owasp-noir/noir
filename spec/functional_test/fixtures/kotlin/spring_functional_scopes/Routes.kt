package example

import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.Configuration
import org.springframework.web.reactive.function.server.*

data class Event(val title: String)

@Configuration
class Routes {
    @Bean
    fun routes() = coRouter {
        GET("/events") { req ->
            val id = with(req.headers()) { firstHeader("X-Id") }
            val query = req.run { queryParams().getFirst("before") }
            ServerResponse.ok().bodyValueAndAwait(listOf(id, query))
        }
        POST("/events") {
            val key = "session"
            val sid = with(it.cookies()) { getFirst(key) }
            val event = it.run { awaitBody<Event>() }
            ServerResponse.ok().bodyValueAndAwait(listOf(sid, event))
        }
    }
}
