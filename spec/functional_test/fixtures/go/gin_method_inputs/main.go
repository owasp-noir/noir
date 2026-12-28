package main

import (
	web "net/http"

	"github.com/gin-gonic/gin"
)

const writeMethod = "POST"

type Input struct {
	Label string `json:"label"`
}

func early(c *gin.Context) {
	if c.Request.Method == web.MethodGet {
		_ = c.Query("page")
		return
	}
	_ = c.PostForm("title")
}

func choose(c *gin.Context) {
	method := c.Request.Method
	switch method {
	case "GET", "HEAD":
		_ = c.Query("sort")
	case web.MethodDelete:
		_ = c.Query("unused")
	default:
		_ = c.PostForm("bodyField")
	}
}

func compound(c *gin.Context) {
	req := c.Request
	if req.Method == "POST" && c.Query("test") != "" {
		_ = c.PostForm("name")
	} else {
		_ = c.Query("fallback")
	}
}

func unknown(c *gin.Context) {
	other := struct{ Method string }{c.Query("mode")}
	if other.Method == "GET" {
		_ = c.Query("first")
	} else {
		_ = c.Query("second")
	}
}

func alias(c *gin.Context) {
	r := c
	if m := r.Request.Method; !(m == "POST") {
		_ = c.Query("search")
	} else {
		_ = c.PostForm("save")
	}
}

func binding(c *gin.Context) {
	if c.Request.Method == writeMethod {
		var input Input
		_ = c.ShouldBindJSON(&input)
	} else {
		_ = c.Query("list")
	}
}

func changed(c *gin.Context) {
	c.Request.Method = c.Query("override")
	if c.Request.Method == "GET" {
		_ = c.Query("after")
	}
}

func main() {
	app := gin.New()
	app.GET("/early", early)
	app.POST("/early", early)
	app.GET("/choose", choose)
	app.POST("/choose", choose)
	app.GET("/inline", func(c *gin.Context) {
		if "GET" != c.Request.Method {
			_ = c.Query("other")
		} else {
			_ = c.Query("visible")
		}
	})
	app.GET("/compound", compound)
	app.POST("/compound", compound)
	app.GET("/unknown", unknown)
	app.GET("/alias", alias)
	app.POST("/alias", alias)
	app.GET("/binding", binding)
	app.POST("/binding", binding)
	app.POST("/changed", changed)
}
