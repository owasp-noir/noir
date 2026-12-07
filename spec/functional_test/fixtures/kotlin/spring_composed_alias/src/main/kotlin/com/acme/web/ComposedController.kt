package com.acme.web

import org.springframework.web.bind.annotation.*

@RestController
class ComposedController {
    @AdminGet(["/admin/users"])
    fun users() = "ok"

    @AdminGet(value = ["/admin/named"])
    fun named() = "ok"

    @AdminGet(["/admin/m1", "/admin/m2"])
    fun multi() = "ok"

    @AdminGet([ApiPaths.REPORT])
    fun constant() = "ok"

    @AdminPost(path = ["/admin/pathkw"])
    fun pathkw() = "ok"

    @ReportGet(route = ["/admin/renamed"])
    fun renamed() = "ok"

    @ReportGet(["/admin/renamed_pos"])
    fun renamedPos() = "ok"

    @FlexMapping(path = ["/admin/flex"], method = [RequestMethod.PUT])
    fun flex() = "ok"

    @com.acme.meta.ElevatedDelete(["/admin/imported"])
    fun imported() = "ok"

    @AuditGet
    fun audit() = "ok"
}
