package main

import "github.com/gin-gonic/gin"

func files(r *gin.Engine) {
	r.StaticFile("/only", "only.txt")
}
