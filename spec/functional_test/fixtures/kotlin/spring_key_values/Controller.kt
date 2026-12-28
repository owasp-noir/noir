package example

import jakarta.servlet.http.HttpServletRequest
import org.springframework.web.bind.annotation.*

private const val FIELD = "Org"

@RestController
class SearchController {
    @GetMapping("/items")
    fun items(request: HttpServletRequest): String {
        val key = "user" + "Id"
        val header: String = "X-$FIELD"
        val alias = header
        return listOf(request.getParameter(key), request.getHeader(alias)).joinToString()
    }

    @GetMapping("/paging")
    fun paging(@RequestParam args: Map<String, String>): String {
        val key = "page"
        val limit = ("page" + "Size")
        return listOf(args.getOrElse(key) { args["offset"] }, args[limit]).joinToString()
    }
}
