package main

import "github.com/gin-gonic/gin"

func routes() *gin.Engine {
	r := gin.New()
	r.Match([]string{"GET", "POST"}, "/shared", shared)
	r.GET("/inline", func(c *gin.Context) {
		example := `example:
c.Query("ghost")
c.Request.Header.Get("X-Ghost")`
		_ = example
		c.Request.Header["X-Write"] = nil
		c.Request.Form = make(map[string][]string)
		c.Request.Form["write"] = nil
		key := c.Query("selector")
		_ = c.Query(key)
		_ = c.Query("prefix" + key)
		result := c.Query(
			/* key */ `raw`,
		) + c.Query("say\"hi") + c.Query("\x71")
		if c.Request.Header["X-Check"] == nil {
			for _, value := range c.Request.Header.Values("X-Many") {
				result += value
			}
		}
		c.String(200, "%s", result)
	})
	local := func(c *gin.Context) { _ = c.Query("own") }
	r.GET("/local", local)
	unused := func(c *gin.Context) { _ = c.Query("ghost") }
	_ = unused
	r.POST("/aliases", aliases)
	r.GET("/lookup", func(c *gin.Context) {
		get := c.Query
		_ = get("term")
		_ = store.Query("internal")
	})
	return r
}

func main() { routes() }
