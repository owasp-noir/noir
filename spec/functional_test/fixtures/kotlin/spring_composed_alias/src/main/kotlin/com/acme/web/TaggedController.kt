package com.acme.web

import org.springframework.web.bind.annotation.*

@RestController
@RequestMapping("/tag")
class TaggedController {
    @Tagged(["/admin/not_a_path"])
    fun tagged() = "ok"
}
