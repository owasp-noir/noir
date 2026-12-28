package example

import jakarta.servlet.http.HttpServletRequest
import org.springframework.web.bind.annotation.*

private const val KIND = "kind"
private const val LEVEL = "full"

data class Message(val subject: String)

@RestController
class Messages {
    @GetMapping("/inbox", params = [KIND + "=$LEVEL", "page"], headers = ["X-" + "Trace"])
    fun inbox(@RequestHeader("kind") kind: String, @CookieValue("page") page: String) = kind + page

    @PostMapping("/send", params = ["subject=brief", "version"])
    fun send(@RequestBody msg: Message) = msg
}
