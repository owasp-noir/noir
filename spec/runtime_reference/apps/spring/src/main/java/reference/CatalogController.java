package reference;

import java.util.List;
import java.util.Map;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PatchMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

@RestController
@RequestMapping("/api/catalog")
class CatalogController {
    @GetMapping({"/books", "/publications"})
    List<String> list() {
        return List.of();
    }

    @GetMapping("/books/{id}")
    Map<String, Long> read(@PathVariable Long id) {
        return Map.of("id", id);
    }

    @PatchMapping("/books/{id}")
    Map<String, Long> update(@PathVariable Long id) {
        return Map.of("id", id);
    }

    @PostMapping("/books/{id}/reservations")
    Map<String, Long> reserve(@PathVariable Long id) {
        return Map.of("id", id);
    }
}
