package com.example

import org.springframework.stereotype.Component
import org.springframework.web.servlet.function.ServerRequest
import org.springframework.web.servlet.function.ServerResponse

@Component
class H {
    private fun ok(s: String): ServerResponse = ServerResponse.ok().body(s)

    fun get(r: ServerRequest) = ok("fn_get")
    fun create(r: ServerRequest) = ok("fn_create")
    fun nGet(r: ServerRequest) = ok("nested_get")
    fun cB(r: ServerRequest) = ok("comp_b")
    fun cC(r: ServerRequest) = ok("comp_c")
    fun cGet(r: ServerRequest) = ok("comp_get")
    fun cCreate(r: ServerRequest) = ok("comp_create")
    fun petGet(r: ServerRequest) = ok("pet_get")
    fun petList(r: ServerRequest) = ok("pet_list")
    fun petCreate(r: ServerRequest) = ok("pet_create")
    fun vStatic(r: ServerRequest) = ok("v_static")
    fun vStaticPost(r: ServerRequest) = ok("v_static_post")
    fun vNest(r: ServerRequest) = ok("v_nest")
    fun vA1(r: ServerRequest) = ok("v_a1")
    fun vB2(r: ServerRequest) = ok("v_b2")
    fun vAlias(r: ServerRequest) = ok("v_alias")
    fun vPNest(r: ServerRequest) = ok("v_pred_x")
    fun vPNestY(r: ServerRequest) = ok("v_pred_y")
    fun vLeaf(r: ServerRequest) = ok("v_leaf")
    fun vConst(r: ServerRequest) = ok("v_const")
    fun vTpl(r: ServerRequest) = ok("v_tpl")
    fun vComputed(r: ServerRequest) = ok("v_computed")
    fun vMethod(r: ServerRequest) = ok("v_method")
    fun vC9a(r: ServerRequest) = ok("v_helper_a")
    fun vC9b(r: ServerRequest) = ok("v_helper_b")
    fun vDsl(r: ServerRequest) = ok("v_dsl")
    fun vBuilderNext(r: ServerRequest) = ok("v_builder")
    fun list(r: ServerRequest) = ok("fn_list")
    fun nList(r: ServerRequest) = ok("nested_list")
    fun nCreate(r: ServerRequest) = ok("nested_create")
    fun cA(r: ServerRequest) = ok("comp_a")
    fun vCrud(r: ServerRequest) = ok("v_crud")
    fun vApiLeaf(r: ServerRequest) = ok("v_api_leaf")
    fun vApiUsers(r: ServerRequest) = ok("v_api_users")
}
