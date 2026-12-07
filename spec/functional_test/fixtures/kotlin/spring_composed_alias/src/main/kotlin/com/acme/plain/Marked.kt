package com.acme.plain

// Same simple name as com.acme.one.Marked, but a plain annotation.
@Target(AnnotationTarget.FUNCTION)
annotation class Marked(val value: Array<String> = [])
