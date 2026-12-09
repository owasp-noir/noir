package com.acme;

import java.util.List;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import org.json.simple.JSONObject;
import org.json.simple.parser.JSONParser;
import org.springframework.http.HttpEntity;
import org.springframework.http.RequestEntity;
import org.springframework.web.bind.annotation.*;
import reactor.core.publisher.Flux;
import reactor.core.publisher.Mono;

@RestController
@RequestMapping("/java/orders")
public class OrderController {
    private final ObjectMapper objectMapper = new ObjectMapper();

    @PostMapping("/control")
    public String control(@RequestBody OrderLine line) { return "x"; }

    @PostMapping("/control-list")
    public String controlList(@RequestBody List<OrderLine> lines) { return "x"; }

    // Spring WebFlux reference, "@RequestBody": `handle(@RequestBody Mono<Account> account)`.
    @PostMapping("/mono")
    public Mono<String> mono(@RequestBody Mono<OrderLine> line) { return Mono.just("x"); }

    @PostMapping("/flux")
    public Mono<String> flux(@RequestBody Flux<OrderLine> lines) { return Mono.just("x"); }

    // Spring MVC reference, "HttpEntity": same as @RequestBody plus headers.
    @PostMapping("/http-entity")
    public String httpEntity(HttpEntity<OrderLine> entity) { return "x"; }

    @PostMapping("/request-entity")
    public String requestEntity(RequestEntity<OrderLine> entity) { return "x"; }

    @PostMapping("/raw-json")
    public String rawJson(@RequestBody String jsonBody) throws Exception {
        JSONObject data = (JSONObject) new JSONParser().parse(jsonBody);
        return (String) data.get("paymentKey");
    }

    @PostMapping("/raw-jackson")
    public String rawJackson(@RequestBody String jsonBody) throws Exception {
        JsonNode data = objectMapper.readTree(jsonBody);
        return data.get("paymentKey").asText();
    }

    @PostMapping(value = "/raw-text", consumes = "text/plain")
    public String rawText(@RequestBody java.lang.String payload, @RequestParam String mode) {
        return mode + payload;
    }

    @PostMapping("/raw-opaque")
    public String rawOpaque(@RequestBody String payload) throws Exception {
        {
            JSONObject data = (JSONObject) new JSONParser().parse(payload);
        }
        {
            JSONObject data = new JSONObject();
            JSONObject replaced = (JSONObject) new JSONParser().parse(payload);
            replaced = new JSONObject();
            return data.get("source") + ":" + replaced.get("other");
        }
    }
}
