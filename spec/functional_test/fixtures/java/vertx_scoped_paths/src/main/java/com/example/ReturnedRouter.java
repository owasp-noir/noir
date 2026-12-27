package com.example;

import io.vertx.core.Vertx;
import io.vertx.ext.web.Router;
import java.util.List;

// Another file mounts this router, under a prefix this one does not tell.
public class ReturnedRouter {
    Router routes(Vertx vertx) {
        Router users = Router.router(vertx);
        for (String n : List.of("r1", "r2")) {
            users.get("/" + n).handler(rc -> rc.end());
        }
        return users;
    }

    void serve(Vertx vertx) {
        Router main = Router.router(vertx);
        for (String n : List.of("s1", "s2")) {
            main.get("/served/" + n).handler(rc -> rc.end());
        }
        vertx.createHttpServer().requestHandler(main).listen(8080);
    }
}
