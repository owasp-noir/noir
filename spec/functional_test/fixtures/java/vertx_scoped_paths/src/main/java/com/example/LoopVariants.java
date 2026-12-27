package com.example;

import io.vertx.core.http.HttpMethod;
import io.vertx.ext.web.Router;
import io.vertx.ext.web.RoutingContext;
import io.vertx.ext.web.handler.StaticHandler;
import jakarta.enterprise.event.Observes;
import java.util.List;

public class LoopVariants {
    static final String BASE = "/pages";
    static final List<String> PAGES = List.of(BASE + "/p1", "/p2");
    static final String[] RESOURCES = {"cats", "dogs"};

    record Res(String path, String label) {}

    void init(@Observes Router router) {
        // 한글: byte and character offsets differ from here on.
        String note = "한글";
        for (String name : List.of("a1", "a2")) {
            router.get("/mid/" + name + "/info").handler(rc -> rc.end());
        }
        for (String name : List.of("v1", "v2")) {
            for (String res : RESOURCES) {
                router.get("/" + name + "/" + res).handler(rc -> rc.end());
            }
        }
        List.of("c1", "c2").forEach(n -> router.get("/each/" + n).handler(rc -> rc.end()));
        // The handler's own branch and return skip no registration.
        for (String n : new String[] {"d1", "d2"}) {
            router.get("/branchy/" + n).handler(rc -> {
                if (rc.queryParam("q").isEmpty()) {
                    rc.end();
                    return;
                }
                rc.end("q");
            });
        }
        for (String n : List.of("e1", "e2")) {
            router.route(HttpMethod.PUT, "/form/" + n).handler(rc -> rc.end());
            router.route("/any/" + n).handler(this::any);
            router.route().method(HttpMethod.PATCH).path("/fluent/" + n).handler(rc -> rc.end());
            router.route("/assets/" + n + "/*").handler(StaticHandler.create(n));
            router.route("/filtered/" + n).handler(rc -> rc.next());
        }
        for (String page : PAGES) {
            router.get(page).handler(rc -> rc.end());
        }
        for (String n : List.of("h1", "h2")) {
            String path = "/alias/" + n;
            router.get(path).handler(rc -> rc.end());
        }
        for (Res r : List.of(new Res("j1", "one"), new Res("j2", "two"))) {
            router.get("/rec/" + r.path() + "/" + r.label()).handler(rc -> rc.end());
        }
        for (HttpMethod m : List.of(HttpMethod.GET, HttpMethod.POST)) {
            router.route(m, "/verbs").handler(rc -> rc.end());
        }
        router.get("/a+b").handler(rc -> rc.end());
        router.get("/top" + BASE + "/end").handler(rc -> rc.end());
    }

    private void any(RoutingContext rc) {
        audit(rc.queryParam("trace"));
        rc.end();
    }
}
