package com.example

import org.springframework.web.bind.annotation.*

const val GUIDE = """
object Phantom
const val API = "/ghost"
"""
const val API = "/live"

class Paths(
    val label: String = "(",
) {
    companion object {
        const val USERS = "/users"
    }
}

@RestController
@RequestMapping(API)
class Routes {
    @GetMapping(Paths.USERS)
    fun users() = "ok"
}
