package main

import (
	"context"

	"github.com/cloudwego/hertz/pkg/app"
	"github.com/cloudwego/hertz/pkg/app/server"
)

func main() {
	h := server.Default()
	h.GET("/ping", func(c context.Context, ctx *app.RequestContext) {
		ctx.JSON(200, "pong")
	})
	h.Static("/static", "./public")
	h.Group("/v1").Static("/docs", "./public")
	h.Group("/v2").StaticFile("/readme", "public/ok.txt")
	h.Spin()
}
