package com.example;

import io.vertx.core.Vertx;
import io.vertx.ext.web.Router;
import jakarta.enterprise.event.Observes;
import java.util.List;

public class LoopShadow {
    static final String item = "fielditem";
    static final String admin = "admin";

    void init(@Observes Router router) {
        router.get("/fieldonly/" + item).handler(rc -> rc.end());
        for (String item : List.of("g1", "g2")) {
            router.get("/shadow/" + item).handler(rc -> rc.end());
        }
    }

    // A child router that shares its name with a String field.
    void named(Router router, Vertx vertx) {
        Router admin = Router.router(vertx);
        admin.get("/stats").handler(rc -> rc.end());
        router.mountSubRouter("/named", admin);
    }

    void prefixed(Router router, String item) {
        router.get("/param/" + item).handler(rc -> rc.end());
    }
}
