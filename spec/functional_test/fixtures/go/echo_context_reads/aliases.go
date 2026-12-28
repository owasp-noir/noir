package main

import web "github.com/labstack/echo/v4"

type lookup struct{}

func (lookup) QueryParam(key string) string { return key }

var store lookup

const prefix = "sort"

func aliases(c web.Context) error {
	ctx := c
	h := ctx.Request().Header
	_ = h.Get("X-Trace")
	q := ctx.QueryParams()
	_ = q.Get(prefix + "_by")
	var input struct {
		Title string `json:"title"`
	}
	_ = ctx.Bind(&input)
	if ctx := store; ctx.QueryParam("ignore") != "" {
		_ = ctx.QueryParam("hidden")
	}
	_ = ctx.QueryParam("visible")
	return nil
}
