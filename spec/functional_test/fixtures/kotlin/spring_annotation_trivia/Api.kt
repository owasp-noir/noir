import org.springframework.web.bind.annotation.*

@RestController
@RequestMapping("/api")
class Api {
    @GetMapping("/items" /* prefix */ + /* suffix */ "/live")
    fun list() = "ok"

    @RequestMapping(path = /* routes */ ["/a", "/b"], method = /* verb */ [RequestMethod.POST])
    fun create() = "ok"

    @GetMapping("/\uD83D\uDE80")
    fun rocket() = "ok"
}
