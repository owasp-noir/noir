package com.example;

import io.vertx.core.Vertx;
import io.vertx.ext.web.Router;
import jakarta.enterprise.event.Observes;
import java.util.List;

// Routers mounted under a name or a prefix this file does not tell.
public class UncertainMounts {
    void init(@Observes Router router, Vertx vertx, String prefix) {
        for (String n : List.of("root1", "root2")) {
            router.get("/" + n).handler(rc -> rc.end());
        }
        router.mountSubRouter("/api", api(vertx));
        router.mountSubRouter("/returned", new ReturnedRouter().routes(vertx));

        Router crud = Router.router(vertx);
        fill(crud);
        router.mountSubRouter("/crud", crud);

        Router tenant = Router.router(vertx);
        for (String n : List.of("t1", "t2")) {
            tenant.get("/" + n).handler(rc -> rc.end());
        }
        router.mountSubRouter(prefix, tenant);
    }

    Router api(Vertx vertx) {
        Router made = Router.router(vertx);
        for (String n : List.of("f1", "f2")) {
            made.get("/" + n).handler(rc -> rc.end());
        }
        return made;
    }

    void fill(Router target) {
        for (String n : List.of("u1", "u2")) {
            target.get("/" + n).handler(rc -> rc.end());
        }
    }

    // Their literal routes hang under a prefix too, so none is at the root.
    void literals(@Observes Router router, Vertx vertx, List<String> tenants) {
        Router admin = Router.router(vertx);
        admin.get("/tenant-stats").handler(rc -> rc.end());
        Router skipped = Router.router(vertx);
        skipped.get("/skipped-stats").handler(rc -> rc.end());
        Router joined = Router.router(vertx);
        joined.get("/joined-stats").handler(rc -> rc.end());
        for (String t : tenants) {
            router.mountSubRouter("/" + t, admin);
            router.route("/" + t + "/*").subRouter(joined);
        }
        for (String t : List.of("s1", "s2")) {
            if (t.equals("s2")) {
                continue;
            }
            router.mountSubRouter("/" + t, skipped);
        }
    }

    // The same variable name is a router of its own here.
    void alone(Vertx vertx) {
        Router admin = Router.router(vertx);
        admin.get("/alone").handler(rc -> rc.end());
        vertx.createHttpServer().requestHandler(admin).listen(8080);
    }

    // `child` is another router in each method, so neither mount serves /cx.
    void skipping(@Observes Router router, Vertx vertx) {
        Router child = Router.router(vertx);
        child.get("/cx").handler(rc -> rc.end());
        for (String v : List.of("s1", "s2")) {
            if (v.equals("s2")) continue;
            router.mountSubRouter("/" + v, child);
        }
    }

    void literal(@Observes Router router, Vertx vertx) {
        Router child = Router.router(vertx);
        child.get("/cy").handler(rc -> rc.end());
        router.mountSubRouter("/b", child);
    }

    // Another router named child that serves requests itself.
    void management(Vertx vertx) {
        Router child = Router.router(vertx);
        child.get("/metrics").handler(rc -> rc.end());
        vertx.createHttpServer().requestHandler(child).listen(9090);
    }

    // The outer prefix is unknown, so /in/deep is not at the root.
    void nested(@Observes Router router, Vertx vertx, List<String> given) {
        Router api = Router.router(vertx);
        Router inner = Router.router(vertx);
        inner.get("/deep").handler(rc -> rc.end());
        api.mountSubRouter("/in", inner);
        for (String v : given) {
            router.mountSubRouter("/" + v, api);
        }
    }

    // Served under each argument, so at /{name}/helped and never at /helped.
    void helper(Router router, Vertx vertx, String name) {
        Router helped = Router.router(vertx);
        helped.get("/helped").handler(rc -> rc.end());
        router.mountSubRouter("/" + name, helped);
    }
}
