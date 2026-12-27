package com.example;

import io.vertx.core.Vertx;
import io.vertx.ext.web.Router;
import jakarta.enterprise.event.Observes;
import java.util.List;

public class LoopMounts {
    private Router current;
    private Router assigned;
    private final Router own = Router.router(Vertx.vertx());

    void init(@Observes Router router, Vertx vertx) {
        Router child = Router.router(vertx);
        for (String n : List.of("i1", "i2")) {
            child.get("/" + n).handler(rc -> rc.end());
        }
        child.get("/plain").handler(rc -> rc.end());
        for (String p : List.of("m1", "m2")) {
            router.route("/" + p + "/*").subRouter(child);
        }
    }

    // The same variable name is another router here.
    void other(@Observes Router router, Vertx vertx) {
        Router child = Router.router(vertx);
        for (String n : List.of("o1", "o2")) {
            child.get("/" + n).handler(rc -> rc.end());
        }
        router.mountSubRouter("/other", child);
    }

    // One router per iteration: its route and its mount go together.
    void versions(@Observes Router router, Vertx vertx) {
        for (String v : List.of("w1", "w2")) {
            Router versioned = Router.router(vertx);
            versioned.get("/about-" + v).handler(rc -> rc.end());
            router.mountSubRouter("/" + v, versioned);
        }
    }

    // Declared outside the loop, created inside it: /w1/late-w2 is not served.
    void reused(@Observes Router router, Vertx vertx) {
        Router late;
        for (String v : List.of("w1", "w2")) {
            late = Router.router(vertx);
            late.get("/late-" + v).handler(rc -> rc.end());
            late.get("/late-plain").handler(rc -> rc.end());
            router.mountSubRouter("/" + v, late);
        }
        List.of("w1", "w2").forEach(v -> {
            current = Router.router(vertx);
            current.get("/current-" + v).handler(rc -> rc.end());
            router.mountSubRouter("/" + v, current);
        });
        for (String v : List.of("w1", "w2")) {
            renew(vertx);
            assigned.get("/assigned-" + v).handler(rc -> rc.end());
            this.assigned.get("/assigned-plain").handler(rc -> rc.end());
            router.mountSubRouter("/" + v, this.assigned);
        }
    }

    private void renew(Vertx vertx) {
        assigned = Router.router(vertx);
    }

    // `this.own` is the field `own`: its route is under the mounts only.
    void field(@Observes Router router) {
        this.own.get("/own").handler(rc -> rc.end());
        for (String v : List.of("w1", "w2")) {
            router.mountSubRouter("/" + v, this.own);
        }
    }

    void chained(@Observes Router router, Vertx vertx) {
        Router outer = Router.router(vertx);
        Router inner = Router.router(vertx);
        inner.get("/chained").handler(rc -> rc.end());
        outer.mountSubRouter("/in", inner);
        for (String v : List.of("c1", "c2")) {
            router.mountSubRouter("/" + v, outer);
        }
    }
}
