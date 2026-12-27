package com.example;

import io.vertx.core.Vertx;
import io.vertx.core.http.HttpMethod;
import io.vertx.ext.web.Router;
import jakarta.enterprise.event.Observes;
import java.util.List;

public class RouterSetup {
    static final String[] PROBES = {"live", "ready"};

    void init(@Observes Router router, Vertx vertx) {
        router.get("/status").handler(rc -> rc.end());
        for (String name : List.of("alpha", "beta"))
            router.get("/" + name).handler(rc -> rc.end());
        for (String probe : PROBES)
            router.get("/probe/" + probe).handler(rc -> rc.end());

        // Neighbours whose path needs no scope.
        router.route(HttpMethod.DELETE, "/sessions/:sid").handler(rc -> rc.end());
        router.route().method(HttpMethod.PATCH).path("/prefs").handler(rc -> rc.end());
        Router admin = Router.router(vertx);
        admin.get("/stats").handler(rc -> rc.end());
        router.route("/admin/*").subRouter(admin);
    }
}
