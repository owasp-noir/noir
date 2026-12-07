package com.acme.web

import org.springframework.web.bind.annotation.*

@RestController
@RequestMapping("/first")
class FirstController {
    @GetMapping("/f")
    fun f() = "ok"
}

// A composed class prefix on a class that is not first in its file.
@ApiRoot(["/v10"])
class LateRootController {
    @GetMapping("/items")
    fun items() = "ok"

    @AdminGet(["/deep"])
    fun deep() = "ok"
}
