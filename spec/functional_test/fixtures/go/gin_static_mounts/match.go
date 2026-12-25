package main

import "github.com/gin-gonic/gin"

func matches(r *gin.Engine) {
	r.Match([]string{"GET", "POST"}, "/both", func(c *gin.Context) {
		_ = c.GetHeader("X-Source")
	})
}
