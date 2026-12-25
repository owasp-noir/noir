package main

import (
	"net/http"

	"github.com/gin-gonic/gin"
)

func filesFS(r *gin.Engine) {
	r.
		StaticFileFS("/fs-only", "index.txt", http.Dir("."))
}
