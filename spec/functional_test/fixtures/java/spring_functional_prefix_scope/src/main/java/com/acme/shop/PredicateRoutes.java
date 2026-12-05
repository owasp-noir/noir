package com.acme.shop;

import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.web.reactive.function.server.HandlerFunction;
import org.springframework.web.reactive.function.server.RequestPredicates;
import org.springframework.web.reactive.function.server.RouterFunction;
import org.springframework.web.reactive.function.server.ServerResponse;

import static org.springframework.http.MediaType.APPLICATION_JSON;
import static org.springframework.http.MediaType.APPLICATION_XML;
import static org.springframework.web.reactive.function.server.RequestPredicates.accept;
import static org.springframework.web.reactive.function.server.RequestPredicates.contentType;
import static org.springframework.web.reactive.function.server.RequestPredicates.path;
import static org.springframework.web.reactive.function.server.RouterFunctions.route;
import static org.springframework.web.reactive.function.server.ServerResponse.ok;

@Configuration
class PredicateRoutes {

    static HandlerFunction<ServerResponse> reply(String marker) {
        return req -> ok().bodyValue(marker);
    }

    // Predicate-only verbs: each serves the enclosing prefix.
    @Bean
    RouterFunction<ServerResponse> filters() {
        return route()
            .path("/filters", f -> f
                .GET(accept(APPLICATION_JSON), reply("get"))
                .POST(contentType(APPLICATION_JSON).and(accept(APPLICATION_JSON)), reply("post"))
                .PUT(RequestPredicates.queryParam("mode", "x"), reply("put"))
                .DELETE(RequestPredicates.headers(hs -> hs.firstHeader("X-Del") != null), reply("delete")))
            .build();
    }

    // Three levels deep, with a predicate-only verb at the middle level.
    @Bean
    RouterFunction<ServerResponse> layers() {
        return route()
            .path("/outer", a -> a
                .path("/mid", b -> b
                    .path("/inner", c -> c.GET("/{leaf}", reply("leaf")))
                    .GET(accept(APPLICATION_JSON), reply("mid"))))
            .build();
    }

    // A handler written as a call expression is the only argument.
    @Bean
    RouterFunction<ServerResponse> nested() {
        return route()
            .nest(path("/tree").and(accept(APPLICATION_JSON)), n -> n
                .GET("/{node}", reply("node"))
                .GET(reply("all")))
            .build();
    }

    // Supplier form of the builder's `path`.
    @Bean
    RouterFunction<ServerResponse> supplied() {
        return route()
            .path("/supply", () -> route()
                .GET("/{batch}", reply("batch"))
                .GET(accept(APPLICATION_JSON), reply("batches"))
                .build())
            .build();
    }

    // With no prefix a predicate-only verb matches every path: not `GET /`.
    @Bean
    RouterFunction<ServerResponse> anywhere() {
        return route()
            .GET(accept(APPLICATION_XML), reply("xml"))
            .build();
    }
}
