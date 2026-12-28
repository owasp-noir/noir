package main

import (
	web "net/http"

	"github.com/gin-gonic/gin"
)

const prefix = "filter_"

func selection(c *gin.Context) {
	switch {
	case c.Request.Method == web.MethodGet:
		_ = c.Query("search")
	case c.Request.Method == web.MethodPost:
		_ = c.PostForm("title")
	default:
		_ = c.Query("fallback")
	}
}

func alias(c *gin.Context) {
	write := c.Request.Method == "POST"
	if !write {
		_ = c.Query("list")
		return
	}
	_ = c.PostForm("label")
}

func guard(c *gin.Context) {
	switch {
	case c.Request.Method == "POST" && c.Query("enabled") != "":
		_ = c.PostForm("note")
	case c.Request.Method == "GET":
		_ = c.Query("sort")
	default:
		_ = c.Query("other")
	}
}

func keys(c *gin.Context) {
	for _, field := range []string{"name", "age"} {
		_ = c.Query(prefix + field)
	}
}

func headers(c *gin.Context) {
	keys := [...]string{"X-Trace", "X-Request"}
	for _, key := range keys {
		_ = c.GetHeader(key)
	}
}

func stores(c *gin.Context) {
	for _, key := range []string{"a", "b"} {
		_, _ = c.Cookie(key)
	}
}

func bound(c *gin.Context) {
	type Input struct {
		Label string `json:"label"`
	}
	switch {
	case c.Request.Method == "POST":
		var input Input
		_ = c.ShouldBindJSON(&input)
	default:
		_ = c.Query("page")
	}
}

func detail(c *gin.Context) {
	switch {
	case c.Request.Method == "GET":
		if c.Query("mode") == "show" {
			break
		}
		return
	default:
		return
	}
	_ = c.Query("detail")
}

func empty(c *gin.Context) {
	for _, key := range []string{} {
		_ = c.Query(key)
	}
	_ = c.Query("keep")
}

func main() {
	app := gin.New()
	app.GET("/selection", selection)
	app.POST("/selection", selection)
	app.GET("/alias", alias)
	app.POST("/alias", alias)
	app.GET("/guard", guard)
	app.POST("/guard", guard)
	app.GET("/keys", keys)
	app.GET("/headers", headers)
	app.GET("/stores", stores)
	app.GET("/bound", bound)
	app.POST("/bound", bound)
	app.GET("/detail", detail)
	app.POST("/detail", detail)
	app.GET("/empty", empty)
}
