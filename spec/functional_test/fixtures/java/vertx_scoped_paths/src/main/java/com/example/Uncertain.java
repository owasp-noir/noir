package com.example;

import io.vertx.ext.web.Router;
import jakarta.enterprise.event.Observes;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;

// None of these loops tells which routes it registers.
public class Uncertain {
    void init(@Observes Router router, Map<String, String> cache, List<String> given) {
        router.get("/certain").handler(rc -> rc.end());
        for (String n : List.of("k1", "k2")) {
            if (n.equals("k2")) {
                continue;
            }
            router.get("/skip/" + n).handler(rc -> rc.end());
        }
        List<String> names = new ArrayList<>(List.of("n1", "n2"));
        names.remove("n2");
        for (String n : names) {
            router.get("/mut/" + n).handler(rc -> rc.end());
        }
        for (String n : List.of("o1", "o2")) {
            cache.put("/cache/" + n, n);
            router.get("/lower/" + n.toLowerCase()).handler(rc -> rc.end());
            for (String g : given) {
                router.get("/inner/" + n).handler(rc -> rc.end());
            }
        }
        char v = '0';
        for (String n : List.of("z1", "z2")) {
            v++;
            router.get("/count/" + v + n).handler(rc -> rc.end());
            boolean ok = n.equals("z1") && router.get("/and/" + n).handler(rc -> rc.end()) != null;
        }
        for (String n : LoopNames.SHARED) {
            router.get("/shared/" + n).handler(rc -> rc.end());
        }
        for (int i = 0; i < 2; i++) {
            router.get("/index/" + i).handler(rc -> rc.end());
        }
        String late = "/late";
        late = given.get(0);
        router.get(late).handler(rc -> rc.end());
    }
}
