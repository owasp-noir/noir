package com.acme.web

import com.acme.one.Scoped
import org.springframework.web.bind.annotation.*

// Two annotation classes are named Scoped; the import picks the aliased one.
@RestController
@RequestMapping("/scoped")
class ScopedController {
    @Scoped(["/x"])
    fun scoped() = "ok"
}
