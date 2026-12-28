package demo;

import org.springframework.web.bind.annotation.*;

@RestController
@RequestMapping("/${catalog.version:v1}")
class ItemsController {
    @GetMapping("/${catalog.path:items}")
    public String list(@RequestParam("page") int page) {
        return "";
    }
}
