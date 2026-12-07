package com.acme.two

import org.springframework.web.bind.annotation.*

// Same simple name as com.acme.one.Scoped, but `value` is not aliased.
@Target(AnnotationTarget.FUNCTION)
@RequestMapping(method = [RequestMethod.GET])
annotation class Scoped(
    val value: Array<String> = []
)
