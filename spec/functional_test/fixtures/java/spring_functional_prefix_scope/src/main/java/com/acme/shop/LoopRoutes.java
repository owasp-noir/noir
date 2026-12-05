package com.acme.shop;

import java.util.List;

import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.web.reactive.function.server.RouterFunction;
import org.springframework.web.reactive.function.server.RouterFunctions;
import org.springframework.web.reactive.function.server.ServerResponse;

import static org.springframework.http.MediaType.APPLICATION_JSON;
import static org.springframework.web.reactive.function.server.RequestPredicates.accept;
import static org.springframework.web.reactive.function.server.RouterFunctions.route;
import static org.springframework.web.reactive.function.server.ServerResponse.ok;

@Configuration
class LoopRoutes {

    static final String[] REGIONS = {"/east", "/west"};

    record Zone(String id, String mount) {}

    // for-each over a same-file array constant; the loop variable is the prefix.
    @Bean
    RouterFunction<ServerResponse> regions() {
        RouterFunctions.Builder builder = route();
        for (String region : REGIONS)
            builder.path(region, b -> b.GET("/stores/{store}", req -> ok().bodyValue(region)));
        return builder.build();
    }

    // `forEach` over an inline record table, with a predicate-only verb.
    @Bean
    RouterFunction<ServerResponse> zones() {
        RouterFunctions.Builder builder = route();
        List.of(new Zone("n", "/north"), new Zone("s", "/south")).forEach(z -> builder.path(z.mount(), b -> b
            .GET("/racks/{rack}", req -> ok().bodyValue(z.id()))
            .GET(accept(APPLICATION_JSON), req -> ok().bodyValue("racks"))));
        return builder.build();
    }

    // Two methods bind the same names to different tables: each reads its own.
    @Bean
    RouterFunction<ServerResponse> first() {
        List<String> prefixes = List.of("/red");
        RouterFunctions.Builder builder = route();
        for (String p : prefixes) {
            builder.path(p, b -> b.GET("/first/{id}", req -> ok().bodyValue("first")));
        }
        return builder.build();
    }

    @Bean
    RouterFunction<ServerResponse> second() {
        List<String> prefixes = List.of("/blue");
        RouterFunctions.Builder builder = route();
        for (String p : prefixes) {
            builder.path(p, b -> b.GET("/second/{id}", req -> ok().bodyValue("second"))
                .GET(accept(APPLICATION_JSON), req -> ok().bodyValue("seconds")));
        }
        return builder.build();
    }

    // A table from a method call or a stream pipeline is not evaluated.
    @Bean
    RouterFunction<ServerResponse> loaded() {
        RouterFunctions.Builder builder = route();
        for (String p : loadPrefixes()) {
            builder.path(p, b -> b.GET("/loaded/{id}", req -> ok().bodyValue("loaded")));
        }
        List.of("/a", "/b").stream().map(x -> x + "/v1").forEach(q -> builder.path(q, b -> b
            .GET("/mapped/{id}", req -> ok().bodyValue("mapped"))));
        return builder.build();
    }

    // A helper's parameter needs the caller's argument: left unresolved.
    private RouterFunction<ServerResponse> resource(String prefix) {
        return route().path(prefix, b -> b
            .GET("/items/{item}", req -> ok().bodyValue("item"))
            .GET(accept(APPLICATION_JSON), req -> ok().bodyValue("items"))).build();
    }

    @Bean
    RouterFunction<ServerResponse> helpers() {
        return resource("/left").and(resource("/right"));
    }

    // An overridden accessor is not the constructor argument.
    record Versioned(String root) {
        public String root() {
            return "/v2" + root;
        }
    }

    @Bean
    RouterFunction<ServerResponse> versioned() {
        RouterFunctions.Builder builder = route();
        for (Versioned v : List.of(new Versioned("/docs"))) {
            builder.path(v.root(), b -> b.GET("/pages/{page}", req -> ok().bodyValue("page")));
        }
        return builder.build();
    }

    private List<String> loadPrefixes() {
        return List.of("/c");
    }
}
