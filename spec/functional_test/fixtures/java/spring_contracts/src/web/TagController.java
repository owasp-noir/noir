package web;

import java.util.List;
import org.springframework.web.bind.annotation.*;

record Tag(String label) {}

abstract class Base<T> {
    @PostMapping("/batch")
    public abstract void batch(@RequestBody List<T> values);
}

abstract class Middle<U> extends Base<U> {}

@RestController
@RequestMapping("/tags")
public class TagController extends Middle<Tag> {
    @Override
    public void batch(List<Tag> values) {}
}
