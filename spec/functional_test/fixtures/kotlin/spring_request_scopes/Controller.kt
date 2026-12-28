package example

import jakarta.servlet.http.HttpServletRequest
import org.springframework.web.bind.annotation.*

@RestController
class Reports {
    @GetMapping("/report")
    fun report(request: HttpServletRequest) = with(request) {
        val unused = { request.getParameter("obsolete") }
        listOf(getParameter("format"), this.getHeader("X-Trace"), parameterMap["fields"]).joinToString()
    }

    @GetMapping("/audit")
    fun audit(request: HttpServletRequest): String? {
        val input = request.apply { println(getIntHeader("X-Depth")) }
        return input.also { println(it.getHeader("X-Team")) }.getParameter("after")
    }
}
