package main

import (
	"path"

	"example.com/stringroutes/paths"
	"github.com/gin-gonic/gin"
)

func main() {
	r := gin.New()
	const a, b = "/const-a", "/const-b"
	r.GET(a, handler)
	r.GET(b, handler)
	var c, d string = "/var-c", "/var-d"
	r.GET(c, handler)
	r.GET(d, handler)
	e, f := "/local-e", "/local-f"
	r.GET(e, handler)
	r.GET(f, handler)
	r.GET(paths.A, handler)
	r.GET(paths.B, handler)
	r.GET(paths.Repeated, handler)
	r.GET(path.Join("/api", "../clean", "./item"), handler)
	r.
		GET("/split-selector", handler)
	r.
		Group("/split-group").GET("/item", handler)
}

func handler(c *gin.Context) {
	_ = c.Query("search")
}
