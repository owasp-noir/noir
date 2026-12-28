package example

import org.springframework.web.bind.annotation.*

@RestController
class VersionsController {
    @RequestMapping(path = ["/v1", "/v2"], method = [RequestMethod.GET, RequestMethod.POST], params = ["mode=short"])
    fun versions(@RequestHeader("X-Locale") language: String) = language

    @GetMapping("/next")
    fun next(@RequestParam cursor: String) = cursor
}
