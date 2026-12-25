package demo.router;

import java.util.function.Supplier;
import org.springframework.web.reactive.function.server.*;
import static org.springframework.web.reactive.function.server.RequestPredicates.path;
import static org.springframework.web.reactive.function.server.RouterFunctions.route;

class SupplierRouter {
    private static final String TITLE = "알림";
    private static final String SCOPE = "/teams/{team}";

    RouterFunction<ServerResponse> endpoint() {
        return route()
            .nest(path(SCOPE), items())
            .nest(path("/mine"), this.items())
            .nest(path("/other"), other.items())
            .build();
    }

    Supplier<RouterFunction<ServerResponse>> items() {
        return () -> route()
            .GET("/messages", req -> ServerResponse.ok().build())
            .path("/inbox", b -> b.DELETE("/{id}", req -> ServerResponse.ok().build()))
            .build();
    }

    private ExternalRoutes other;
}

class OtherRouter {
    RouterFunction<ServerResponse> endpoint() {
        return route().nest(path("/second"), items()).build();
    }

    Supplier<RouterFunction<ServerResponse>> items() {
        return () -> route().GET("/sibling", req -> ServerResponse.ok().build()).build();
    }
}
