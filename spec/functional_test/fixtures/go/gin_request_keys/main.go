package main

import "github.com/gin-gonic/gin"

func readKey(c *gin.Context, key string) {
	_ = c.Query(key)
}

func relay(c *gin.Context, part string) {
	readHeader(c, "X-" + part)
}

func readHeader(c *gin.Context, key string) {
	_ = c.GetHeader(key)
}

func main() {
	app := gin.New()
	app.GET("/agent", func(c *gin.Context) {
		_ = c.Request.UserAgent()
	})
	app.GET("/referrer", func(c *gin.Context) {
		req := c.Request
		_ = req.Referer()
	})
	app.GET("/cookies", func(c *gin.Context) {
		_ = c.Request.CookiesNamed("theme")
	})
	app.GET("/helper", func(c *gin.Context) {
		readKey(c, "page")
	})
	app.GET("/forward", func(c *gin.Context) {
		relay(c, "Trace")
	})
	app.GET("/alias", func(c *gin.Context) {
		key := "sort"
		readKey(c, key)
	})
	app.GET("/dynamic", func(c *gin.Context) {
		readKey(c, c.Query("name"))
	})
	app.GET("/ignored", func(c *gin.Context) {
		readKey(c, "")
	})
}
