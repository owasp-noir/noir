package com.acme.one

import org.springframework.core.annotation.AliasFor
import org.springframework.web.bind.annotation.*

@Target(AnnotationTarget.FUNCTION)
@RequestMapping(method = [RequestMethod.GET])
annotation class Scoped(
    @get:AliasFor(annotation = RequestMapping::class, attribute = "path")
    val value: Array<String> = []
)
