package example

import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.Configuration
import org.springframework.web.reactive.function.server.*

@Configuration
class Routes {
    @Bean
    fun one(h: UserHandler) = coRouter { GET("/one", h::get) }

    @Bean
    fun two(h: GroupHandler) = coRouter { GET("/two", h::get) }
}

class UserHandler {
    suspend fun get(req: ServerRequest) =
        ServerResponse.ok().bodyValueAndAwait(req.queryParam("user"))
}

class GroupHandler {
    suspend fun get(req: ServerRequest) =
        ServerResponse.ok().bodyValueAndAwait(req.headers().firstHeader("X-Group") ?: "")
}
