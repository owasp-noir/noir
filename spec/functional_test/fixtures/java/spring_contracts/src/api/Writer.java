package api;

import org.springframework.web.bind.annotation.*;

@RequestMapping("/v2")
public interface Writer<K, T> {
    @PostMapping("/save")
    void save(@RequestBody T payload);

    @GetMapping("/lookup")
    void lookup(@RequestParam("key") K key);

    @GetMapping("/old")
    void lookup(@RequestHeader("X-Old") String text);
}
