package com.acme.web

import org.springframework.web.bind.annotation.*

// A static composed mapping with no aliased attribute.
@Target(AnnotationTarget.FUNCTION)
@RequestMapping(method = [RequestMethod.GET], path = ["/audit"])
annotation class AuditGet
