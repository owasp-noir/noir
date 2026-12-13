package main

import "github.com/gin-gonic/gin"

func main() {
	router := gin.Default()
	api := router.Group("/api")

	api.GET("/notes", func(c *gin.Context) {
		c.String(200, "%s", c.Query("tag"))
	})

	api.DELETE("/notes/:id", func(c *gin.Context) {
		c.Status(204)
	})

	router.Run()
}
