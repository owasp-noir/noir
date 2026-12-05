package com.acme.shop;

import java.util.List;

import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.web.reactive.function.server.RouterFunction;
import org.springframework.web.reactive.function.server.RouterFunctions;
import org.springframework.web.reactive.function.server.ServerResponse;

import static org.springframework.http.MediaType.APPLICATION_JSON;
import static org.springframework.web.reactive.function.server.RequestPredicates.GET;
import static org.springframework.web.reactive.function.server.RequestPredicates.accept;
import static org.springframework.web.reactive.function.server.RouterFunctions.route;
import static org.springframework.web.reactive.function.server.ServerResponse.ok;

@Configuration
class CatalogRoutes {

    record Section(String label, String base) {}

    // A pattern-less `GET(accept(...), h)` serves the `path(...)` prefix itself.
    @Bean
    RouterFunction<ServerResponse> catalog() {
        return route()
            .path("/catalog", builder -> builder
                .GET("/{sku}", accept(APPLICATION_JSON), req -> ok().bodyValue("one"))
                .GET(accept(APPLICATION_JSON), req -> ok().bodyValue("list"))
                .POST(req -> ok().bodyValue("create")))
            .build();
    }

    // `builder.path(s.base(), ...)` in a for-each over a literal record table
    // registers one prefix per element.
    @Bean
    RouterFunction<ServerResponse> sections() {
        List<Section> sections = List.of(new Section("books", "/books"), new Section("music", "/music"));
        RouterFunctions.Builder builder = route();
        for (Section s : sections) {
            builder.path(s.base(), b -> b.GET("/{slug}",
                req -> ok().bodyValue(s.label())));
        }
        RouterFunction<ServerResponse> ping = route(GET("/ping"), req -> ok().bodyValue("pong"));
        return builder.build().and(ping);
    }
}
