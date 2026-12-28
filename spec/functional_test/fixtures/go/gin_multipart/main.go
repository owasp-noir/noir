package main

import "github.com/gin-gonic/gin"

func upload(c *gin.Context) {
	form, err := c.MultipartForm()
	if err != nil {
		return
	}
	files := form.File["files"]
	for _, file := range files {
		_ = file.Header.Get("Content-Type")
	}
	_ = c.PostForm("name")
}

func main() {
	app := gin.New()
	app.POST("/upload", upload)
	app.POST("/edit", func(c *gin.Context) {
		form, err := c.MultipartForm()
		if err == nil {
			fields := form.Value
			fields["generated"] = nil
			_ = fields["caption"]
		}
	})
}
