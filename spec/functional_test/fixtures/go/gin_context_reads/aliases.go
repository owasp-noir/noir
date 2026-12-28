package main

import web "github.com/gin-gonic/gin"

type lookup struct{}

func (lookup) Query(key string) string { return key }

var store lookup

const prefix = "sort"

func aliases(c *web.Context) {
	ctx := c
	h := ctx.Request.Header
	_ = h.Get("X-Trace")
	q := ctx.Request.URL.Query()
	_ = q.Get(prefix + "_by")
	var input struct {
		Title string `json:"title"`
	}
	_ = ctx.ShouldBindJSON(&input)
	if ctx := store; ctx.Query("ignore") != "" {
		_ = ctx.Query("hidden")
	}
	_ = ctx.Query("visible")
}
