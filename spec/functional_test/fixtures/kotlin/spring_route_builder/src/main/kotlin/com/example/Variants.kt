package com.example

import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.Configuration
import org.springframework.http.HttpMethod
import org.springframework.web.bind.annotation.GetMapping
import org.springframework.web.bind.annotation.RestController
import org.springframework.web.servlet.function.RequestPredicates
import org.springframework.web.servlet.function.RouterFunction
import org.springframework.web.servlet.function.RouterFunctions
import org.springframework.web.servlet.function.RouterFunctions.route
import org.springframework.web.servlet.function.ServerResponse
import org.springframework.web.servlet.function.router

private const val V_BASE = "/v/const"
private val V_SEG = listOf("s1").first()

@RestController
class VCtl {
    @GetMapping("/v/ctl")
    fun ctl(): String = "ctl"
}

@Configuration
class VariantRoutes {
    @Bean
    fun v1(h: H): RouterFunction<ServerResponse> =
        RouterFunctions.route(RequestPredicates.GET("/v/static"), h::vStatic)
            .andRoute(RequestPredicates.POST("/v/static"), h::vStaticPost)

    // The prefix sits outside the inner builder: only /v/nest/{id} is served.
    @Bean
    fun v2(h: H): RouterFunction<ServerResponse> =
        RouterFunctions.nest(
            RequestPredicates.path("/v/nest"),
            RouterFunctions.route().GET("/{id}", h::vNest).build()
        )

    // The same local name in two functions must not cross-wire.
    @Bean
    fun v3a(h: H): RouterFunction<ServerResponse> {
        val b = RouterFunctions.route()
        b.GET("/v/a/one", h::vA1)
        return b.build()
    }

    @Bean
    fun v3b(h: H): RouterFunction<ServerResponse> {
        val b = RouterFunctions.route()
        b.path("/v/b") { c -> c.GET("/two", h::vB2) }
        return b.build()
    }

    @Bean
    fun v4(h: H): RouterFunction<ServerResponse> = route()
        .GET("/v/alias", h::vAlias)
        .nest(RequestPredicates.path("/v/pred")) { b -> b.GET("/x", h::vPNest) }
        .nest(RequestPredicates.path("/v/pred")) { x -> x.GET("/y", h::vPNestY) }
        .build()

    @Bean
    fun v5(h: H): RouterFunction<ServerResponse> = RouterFunctions.route()
        .path("/v/p1") { x -> x.path("/p2") { c -> c.GET("/leaf", h::vLeaf) } }
        .build()

    @Bean
    fun v6(h: H): RouterFunction<ServerResponse> = RouterFunctions.route()
        .path(V_BASE) { b -> b.GET("/x", h::vConst) }
        .GET("$V_BASE/tpl", h::vTpl)
        .build()

    // Computed at runtime: left unresolved.
    @Bean
    fun v7(h: H): RouterFunction<ServerResponse> = RouterFunctions.route()
        .GET("/v/" + V_SEG + "/x", h::vComputed)
        .route(RequestPredicates.method(HttpMethod.GET).and(RequestPredicates.path("/v/method")), h::vMethod)
        .build()

    private fun leaf9(h: H): RouterFunction<ServerResponse> =
        RouterFunctions.route().GET("/v/helper/a", h::vC9a).build()

    @Bean
    fun v8(h: H): RouterFunction<ServerResponse> =
        leaf9(h).and(RouterFunctions.route().GET("/v/helper/b", h::vC9b).build())

    @Bean
    fun v9dsl(h: H): RouterFunction<ServerResponse> = router {
        GET("/v/dsl", h::vDsl)
    }

    @Bean
    fun v9builder(h: H): RouterFunction<ServerResponse> =
        RouterFunctions.route().GET("/v/builder", h::vBuilderNext).build()
}

// A parameter shadows the same-named constant: crud()'s prefix is only
// known at its call sites, so its routes stay unresolved (never /default).
private val prefix = "/default"

// A helper function and a class property mounted under nest(path(..)) are
// served only under that prefix, never at /leaf or /users.
@Configuration
class MountedRoutes(h: H) {
    private val users = RouterFunctions.route().GET("/users", h::vApiUsers).build()

    private fun crud(prefix: String, h: H): RouterFunction<ServerResponse> =
        RouterFunctions.route().path(prefix) { b -> b.GET("/{id}", h::vCrud) }.build()

    private fun leaf(h: H): RouterFunction<ServerResponse> =
        RouterFunctions.route().GET("/leaf", h::vApiLeaf).build()

    @Bean
    fun crudRoutes(h: H): RouterFunction<ServerResponse> = crud("/v/crud", h).and(crud("/v/other", h))

    @Bean
    fun mounted(h: H): RouterFunction<ServerResponse> =
        RouterFunctions.nest(RequestPredicates.path("/v/api"), leaf(h))
            .and(RouterFunctions.route().nest(RequestPredicates.path("/v/api")) { b -> b.add(users) }.build())
}
