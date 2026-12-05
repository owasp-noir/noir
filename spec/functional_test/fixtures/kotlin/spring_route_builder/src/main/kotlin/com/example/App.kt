package com.example

import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.Configuration
import org.springframework.http.MediaType
import org.springframework.web.servlet.function.RequestPredicates
import org.springframework.web.servlet.function.RouterFunction
import org.springframework.web.servlet.function.RouterFunctions
import org.springframework.web.servlet.function.ServerResponse

// Only the Java-style builder: no `router {` anywhere in this file.
@Configuration
class R {
    @Bean
    fun r(h: H): RouterFunction<ServerResponse> = RouterFunctions.route()
        .GET("/fn/person/{id}", h::get)
        .POST("/fn/person", h::create)
        .path("/nested/person") { b -> b.GET("/{id}", h::nGet) }
        .build()
            .and(RouterFunctions.route().GET("/comp/b", h::cB).build())
            .andRoute(RequestPredicates.GET("/comp/c"), h::cC)

    // The rest of the issue's routes: path-less verbs under path(), a
    // second verb on one path and a lambda handler.
    @Bean
    fun rest(h: H): RouterFunction<ServerResponse> = RouterFunctions.route()
        .GET("/fn/person", h::list)
        .path("/nested/person") { b -> b.GET(h::nList).POST(h::nCreate) }
        .GET("/lam/a") { req -> ServerResponse.ok().body("lam_a") }
        .build()

    @Bean
    fun composed(h: H): RouterFunction<ServerResponse> {
        val people = RouterFunctions.route().GET("/comp/person/{id}", h::cGet).build()
        return RouterFunctions.route()
            .POST("/comp/person", h::cCreate)
            .add(people)
            .GET("/comp/a", h::cA)
            .path("/nested/pet") { b1 ->
                b1.nest(RequestPredicates.accept(MediaType.APPLICATION_JSON)) { b2 ->
                    b2.GET("/{id}", h::petGet).GET(h::petList)
                }.POST(h::petCreate)
            }
            .build()
    }
}
