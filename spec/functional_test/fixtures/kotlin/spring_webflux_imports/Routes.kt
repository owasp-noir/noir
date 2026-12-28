package example

import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.Configuration
import org.springframework.web.reactive.function.server.coRouter

@Configuration
class Routes {
    @Bean
    fun routes(h: LookupHandler) = coRouter {
        GET(
            "/lookup",
            h::lookup
        )
    }
}
