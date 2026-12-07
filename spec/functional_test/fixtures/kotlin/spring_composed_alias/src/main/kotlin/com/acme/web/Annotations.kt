package com.acme.web

import org.springframework.core.annotation.AliasFor
import org.springframework.web.bind.annotation.*

object ApiPaths {
    const val REPORT = "/admin/const"
}

@Target(AnnotationTarget.FUNCTION)
@RequestMapping(method = [RequestMethod.GET])
annotation class AdminGet(
    @get:AliasFor(annotation = RequestMapping::class, attribute = "path")
    val value: Array<String> = []
)

@Target(AnnotationTarget.FUNCTION)
@RequestMapping(method = [RequestMethod.POST])
annotation class AdminPost(
    @get:AliasFor(annotation = RequestMapping::class, attribute = "path")
    val path: Array<String> = []
)

@Target(AnnotationTarget.FUNCTION)
@RequestMapping(method = [RequestMethod.GET])
annotation class ReportGet(
    @get:AliasFor(annotation = RequestMapping::class, attribute = "path")
    val route: Array<String> = []
)

@Target(AnnotationTarget.FUNCTION)
@RequestMapping
annotation class FlexMapping(
    @get:AliasFor(annotation = RequestMapping::class, attribute = "path")
    val path: Array<String> = [],
    @get:AliasFor(annotation = RequestMapping::class, attribute = "method")
    val method: Array<RequestMethod> = []
)

// No @AliasFor: the argument is not a path.
@Target(AnnotationTarget.FUNCTION)
@RequestMapping(method = [RequestMethod.GET])
annotation class Tagged(
    val value: Array<String> = []
)
