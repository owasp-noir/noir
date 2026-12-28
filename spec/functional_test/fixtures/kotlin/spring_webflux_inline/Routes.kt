package example

import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.Configuration
import org.springframework.web.reactive.function.server.*

data class Message(val text: String)

@Configuration
class Messages {
    @Bean
    fun routes() = coRouter {
        GET("/messages") { req ->
            // req.queryParam("removed")
            val headers = req.headers()
            val lang = headers.firstHeader("X-Lang")
            val before = req.queryParam("before")
            ServerResponse.ok().bodyValueAndAwait(listOf(lang, before))
        }
        POST("/messages") {
            val sid = it.cookies().getFirst("sid")
            val input = it.awaitBody<Message>()
            ServerResponse.ok().bodyValueAndAwait(listOf(sid, input))
        }
    }
}
