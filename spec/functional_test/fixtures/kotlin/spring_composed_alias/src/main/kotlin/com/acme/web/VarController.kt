package com.acme.web

import org.springframework.core.annotation.AliasFor
import org.springframework.web.bind.annotation.*

@Target(AnnotationTarget.FUNCTION)
@RequestMapping(method = [RequestMethod.POST])
annotation class Var(
    @get:AliasFor(annotation = RequestMapping::class, attribute = "path")
    vararg val value: String
)

// Every positional argument binds to the vararg path.
@RestController
@RequestMapping("/r")
class VarController {
    @Var("/v2", "/v3")
    fun many() = "ok"
}
