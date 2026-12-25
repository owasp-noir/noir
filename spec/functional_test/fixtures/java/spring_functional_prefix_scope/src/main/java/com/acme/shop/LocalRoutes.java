package com.acme.shop;

import static org.springframework.web.reactive.function.server.RouterFunctions.route;
import static org.springframework.web.reactive.function.server.RequestPredicates.GET;
import static org.springframework.web.reactive.function.server.RequestPredicates.accept;
import org.springframework.http.MediaType;
import org.springframework.web.reactive.function.server.RouterFunction;
import org.springframework.web.reactive.function.server.ServerRequest;
import org.springframework.web.reactive.function.server.ServerResponse;
import reactor.core.publisher.Mono;

class LocalRoutes {
    RouterFunction<ServerResponse> routes() {
        return route()
            .GET("/local/한글", accept(MediaType.APPLICATION_JSON), this::search)
            .GET("/local/one", this::show)
            .build();
    }

    Mono<ServerResponse> search(ServerRequest request) {
        request.queryParam("term");
        return ServerResponse.ok().build();
    }

    Mono<ServerResponse> show(ServerRequest request) {
        request.queryParam("first");
        return ServerResponse.ok().build();
    }
}

class SecondRoutes {
    RouterFunction<ServerResponse> routes() {
        return route(GET("/local/two"), this::show);
    }

    Mono<ServerResponse> show(ServerRequest request) {
        request.queryParam("second");
        return ServerResponse.ok().build();
    }
}

class DocumentedRoutes {
    RouterFunction<ServerResponse> routes() {
        return SpringdocRouteBuilder.route()
            .path("/documented", b -> b
                .GET(this::list, op -> op.operationId("List"))
                .POST("", accept(MediaType.APPLICATION_JSON), this::add))
            .build();
    }

    Mono<ServerResponse> list(ServerRequest request) { return ServerResponse.ok().build(); }
    Mono<ServerResponse> add(ServerRequest request) { return ServerResponse.ok().build(); }
}
