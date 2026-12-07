package com.acme.web

import org.springframework.core.annotation.AliasFor
import org.springframework.web.bind.annotation.*

@Target(AnnotationTarget.CLASS)
@RestController
@RequestMapping
annotation class ApiRoot(
    @get:AliasFor(annotation = RequestMapping::class, attribute = "path")
    val value: Array<String> = []
)

@ApiRoot(["/v9"])
class V9Controller {
    @GetMapping("/items")
    fun items() = "ok"

    @AdminGet(["/deep"])
    fun deep() = "ok"
}

// The grammar reads this second class as an expression; it keeps its routes.
@RestController
@RequestMapping("/base")
class BasedController {
    @AdminGet(["/x"])
    fun x() = "ok"

    @GetMapping("/plain")
    fun plain() = "ok"
}
