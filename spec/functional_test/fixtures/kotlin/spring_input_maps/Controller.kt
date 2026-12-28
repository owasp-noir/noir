package example

import jakarta.servlet.http.HttpServletRequest
import org.springframework.web.bind.annotation.*

@RestController
class SearchController {
    @GetMapping("/search")
    fun search(request: HttpServletRequest, @RequestParam all: Map<String, String>): String {
        // request.getHeader("X-Old")
        val docs = """all["sample"]"""
        val input = request
        val args = all
        listOf(emptyMap<String, String>()).forEach { all -> println(all["private"]) }
        return listOf(args.getValue("q"), input.getIntHeader("X-Limit"),
            input.getParameterValues("category"), docs).joinToString()
    }

    @GetMapping("/filters")
    fun filters(@RequestParam("facet") values: Map<String, String>) = values["internal"]
}
