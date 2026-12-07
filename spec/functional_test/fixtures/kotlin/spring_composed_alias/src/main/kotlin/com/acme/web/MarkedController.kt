package com.acme.web

import com.acme.plain.Marked
import org.springframework.web.bind.annotation.*

// The plain Marked maps nothing, so its argument is not a path.
@RestController
@RequestMapping("/marked")
class MarkedController {
    @Marked(["/audit-tag"])
    @GetMapping("/real")
    fun real() = "ok"
}
