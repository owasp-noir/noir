package example

import jakarta.servlet.http.HttpServletRequest
import org.springframework.web.bind.annotation.*

object Keys {
    const val PAGE = "page"
}

data class RuntimeKeys(val PAGE: String, val ACCEPT: String)

@RestController
class Documents(private val config: RuntimeKeys) {
    @GetMapping("/preview")
    fun preview(request: HttpServletRequest): String {
        val Keys = config
        val HttpHeaders = config
        return listOf(request.getParameter(Keys.PAGE), request.getHeader(HttpHeaders.ACCEPT),
            request.getHeader("X-View")).joinToString()
    }

    @GetMapping("/browse")
    fun browse(request: HttpServletRequest): String {
        val read = { request.getParameter(Keys.PAGE) }
        val unused = { request.getHeader("X-Obsolete") }
        return read().orEmpty()
    }
}
