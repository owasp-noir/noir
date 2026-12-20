package com.acme.zoo.web.api

/*
import com.acme.zoo.other.CommentedPaths.API
*/
import org.springframework.web.bind.annotation.*

@RestController
@RequestMapping(API)
class CommentedImportController {
    @GetMapping("/commented-import")
    fun route(): String = "ok"
}
