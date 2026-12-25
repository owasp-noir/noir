package main

import "github.com/gin-gonic/gin"

func shared(c *gin.Context) {
	result := c.Request.FormValue("mixed")
	if _, err := c.Cookie("first"); err == nil && c.Request.Header.Get("X-Trace") != "" {
		result += "cookie"
	}
	if _, err := c.Cookie(`second`); err == nil && c.Request.URL.Query().Has("flag") {
		result += "flag"
	}
	if ids := c.Request.URL.
		Query()["ids"]; len(ids) > 0 {
		result += ids[0]
	}
	c.String(200, "%s", result)
}
