package handlers

import "github.com/gin-gonic/gin"

func Update(c *gin.Context) {
	c.Param("id")
	c.GetHeader("If-Match")
}

func List(c *gin.Context) {
	c.Query("page")
}

func Version(c *gin.Context) {
	c.Cookie("session")
}
