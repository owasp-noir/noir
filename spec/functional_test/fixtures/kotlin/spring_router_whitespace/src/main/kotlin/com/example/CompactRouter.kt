package com.example

import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.Configuration
import org.springframework.web.reactive.function.server.ServerResponse
import org.springframework.web.reactive.function.server.router

@Configuration
class CompactRouter {
    @Bean
    fun routes() = router{
        GET("/compact") { _ -> ServerResponse.ok().build() }
    }
}
