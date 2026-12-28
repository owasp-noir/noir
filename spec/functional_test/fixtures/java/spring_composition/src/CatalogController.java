package example;

import org.springframework.web.bind.annotation.*;

@RequestMapping(path = "/ignored", headers = "X-Old", method = RequestMethod.DELETE)
abstract class Base {
    @RequestMapping(path = "/save", params = "draft")
    public abstract void save();
}

@RestController
@RequestMapping(path = "/api", method = RequestMethod.POST)
class CatalogController extends Base implements Catalog {
    @Override
    public void list() {}

    @Override
    public void save() {}
}

@RequestMapping(path = "/reports", headers = "X-View")
interface Reports {
    @GetMapping("/old")
    void view();
}

@RestController
class ReportsController implements Reports {
    @Override
    @PostMapping("/view")
    public void view() {}

    @GetMapping("/new")
    public void latest() {}
}
