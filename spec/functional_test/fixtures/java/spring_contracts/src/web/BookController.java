package web;

import bridge.ServiceApi;
import org.springframework.web.bind.annotation.*;

record Book(String title, int pages) {}

@RestController
public class BookController implements ServiceApi<Book> {
    @Override
    public void save(Book book) {}

    @Override
    @PostMapping("/own")
    public void lookup(@RequestHeader("X-Text") String text) {}

    @Override
    public void lookup(Long key) {}

    // Annotation rows alone cannot distinguish these declarations.
    @GetMapping("/a") public void read(@RequestParam("a") int n) {} @GetMapping("/b") public void read(@RequestHeader("X-B") String b) {}
}
