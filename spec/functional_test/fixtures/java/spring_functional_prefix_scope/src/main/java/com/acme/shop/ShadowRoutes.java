package com.acme.shop;

import java.util.List;

import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.web.reactive.function.server.RequestPredicates;
import org.springframework.web.reactive.function.server.RouterFunction;
import org.springframework.web.reactive.function.server.RouterFunctions;
import org.springframework.web.reactive.function.server.ServerRequest;
import org.springframework.web.reactive.function.server.ServerResponse;
import reactor.core.publisher.Mono;

import static org.springframework.web.reactive.function.server.RouterFunctions.route;
import static org.springframework.web.reactive.function.server.ServerResponse.ok;

@Configuration
class ShadowRoutes {

    private final List<String> prefixes = List.of("/legacy");

    static final String[] MOUNTS = {"/z"};

    @Bean
    RouterFunction<ServerResponse> shadowed() {
        return register(List.of("/v2")).and(mounted(new String[]{"/custom"}));
    }

    // The parameter shadows the field: its value is the caller's, not "/legacy".
    RouterFunction<ServerResponse> register(List<String> prefixes) {
        RouterFunctions.Builder builder = route();
        prefixes.forEach(p -> builder.path(p, b -> b.GET("/s/{id}", req -> ok().bodyValue("s"))));
        return builder.build();
    }

    // Same, with a for-each header over a parameter named like a static table.
    RouterFunction<ServerResponse> mounted(String[] MOUNTS) {
        RouterFunctions.Builder builder = route();
        for (String m : MOUNTS) {
            builder.path(m, b -> b.GET("/m/{id}", req -> ok().bodyValue("m")));
        }
        return builder.build();
    }

    // One-argument lambda and method-reference verbs under a prefix that
    // cannot be evaluated match an unknown path: not `POST /` or `PUT /`.
    private RouterFunction<ServerResponse> helper(String prefix) {
        return route().path(prefix, b -> b
            .GET("/x/{id}", this::show)
            .POST(req -> ok().bodyValue("create"))
            .PUT(this::show)).build();
    }

    @Bean
    RouterFunction<ServerResponse> helpers() {
        return helper("/one");
    }

    // With no prefix they match every path: not `GET /` or `POST /`.
    @Bean
    RouterFunction<ServerResponse> anywhere() {
        return route()
            .GET(req -> ok().bodyValue("any"))
            .POST(this::show)
            .build();
    }

    // A predicate holding a lambda is not the handler.
    @Bean
    RouterFunction<ServerResponse> guarded() {
        return route()
            .path("/guarded", g -> g
                .DELETE(RequestPredicates.headers(hs -> !hs.header("X-Del").isEmpty()),
                    req -> ok().bodyValue(req.queryParam("force").orElse("no"))))
            .build();
    }

    Mono<ServerResponse> show(ServerRequest request) {
        return ok().bodyValue("show");
    }
}
