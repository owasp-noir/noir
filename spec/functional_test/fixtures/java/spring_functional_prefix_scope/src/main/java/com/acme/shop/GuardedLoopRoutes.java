package com.acme.shop;

import java.util.Arrays;
import java.util.List;

import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.web.reactive.function.server.RouterFunction;
import org.springframework.web.reactive.function.server.RouterFunctions;
import org.springframework.web.reactive.function.server.ServerResponse;

import static org.springframework.web.reactive.function.server.RouterFunctions.route;
import static org.springframework.web.reactive.function.server.ServerResponse.ok;

@Configuration
class GuardedLoopRoutes {

    // The body skips "/skip": no element is a certain prefix.
    @Bean
    RouterFunction<ServerResponse> guarded() {
        RouterFunctions.Builder builder = route();
        for (String p : List.of("/keep", "/skip")) {
            if (p.equals("/skip")) continue;
            builder.path(p, b -> b.GET("/{gid}", req -> ok().bodyValue("guarded")));
        }
        return builder.build();
    }

    // The table is changed in place before the loop: "/old" is not served.
    @Bean
    RouterFunction<ServerResponse> mutated() {
        List<String> t = Arrays.asList("/old");
        t.set(0, "/new");
        RouterFunctions.Builder builder = route();
        for (String p : t) {
            builder.path(p, b -> b.GET("/zz", req -> ok().bodyValue("mutated")));
        }
        return builder.build();
    }
}
