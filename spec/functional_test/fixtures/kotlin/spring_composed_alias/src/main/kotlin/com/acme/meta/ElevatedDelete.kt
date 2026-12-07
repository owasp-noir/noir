package com.acme.meta

import org.springframework.core.annotation.AliasFor
import org.springframework.web.bind.annotation.*

@Target(AnnotationTarget.FUNCTION)
@Retention(AnnotationRetention.RUNTIME)
@RequestMapping(method = [RequestMethod.DELETE])
annotation class ElevatedDelete(
    @get:AliasFor(annotation = RequestMapping::class, attribute = "path")
    val value: Array<String> = []
)
