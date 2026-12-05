package com.example

import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.Configuration
import org.springframework.web.servlet.function.RequestPredicates
import org.springframework.web.servlet.function.RouterFunction
import org.springframework.web.servlet.function.RouterFunctions
import org.springframework.web.servlet.function.ServerResponse

@Configuration
class CrossConfig {
    @Bean
    fun cross(h: H) = RouterFunctions.nest(RequestPredicates.path("/cross"), Groups.people(h))

    // path/nest lambdas with the implicit `it` builder.
    @Bean
    fun implicitIt(h: H): RouterFunction<ServerResponse> = RouterFunctions.route()
        .path("/it") { it.GET("/x", h::get) }
        .nest(RequestPredicates.path("/it/nest")) { it.GET("/y", h::get).POST("/y", h::create) }
        .path("/it/outer") { it.path("/inner") { it.GET("/z", h::get) } }
        .build()
}
