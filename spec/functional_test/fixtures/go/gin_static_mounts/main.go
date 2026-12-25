package main

import (
	"net/http"
	"path"

	"github.com/gin-gonic/gin"
)

const assets = "/assets"

func main() {
	r := gin.New()
	g := r.Group("/api")
	dir := path.Join(".", "public")
	g.Static(assets, dir)
	g.StaticFile("/manual", "manual.txt")
	r.Group("/v2").StaticFileFS("/archive", "archive.txt", http.Dir("."))
	mount(r.Group("/one"))
	mount(r.Group("/two"))
	files(r)
	filesFS(r)
	matches(r)
	r.GET("/health", func(c *gin.Context) {
		_ = c.Query("mode")
	})
}

func mount(group *gin.RouterGroup) {
	group.Static("/docs", "public")
	group.StaticFile("/readme", "manual.txt")
}
