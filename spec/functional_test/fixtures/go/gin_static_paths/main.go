package main

import (
	"fmt"
	"net/url"
	p "path"
	"strconv"
	s "strings"

	"github.com/gin-gonic/gin"
)

func main() {
	r := gin.New()
	r.GET(p.Join("/api", s.Trim("::v1::", ":"), s.ToLower("USERS")), list)
	r.POST("/v"+strconv.Itoa(2)+"/items", create)
	r.GET(fmt.Sprintf("/codes/%05d", -42), list)
	r.GET("/encoded/"+url.PathEscape("a/b c+"), list)
	r.GET("/slice"+"/old/ok"[4:], list)
	r.GET(s.ReplaceAll("/legacy/users", "legacy", "v3"), list)
	v4 := r.Group("/v" + fmt.Sprintf("%02d", 4))
	v4.GET("/users/:id", detail)
	v5 := r.Group(s.Join([]string{"", "v5"}, "/"))
	v5.GET(s.TrimSuffix("/status/", "/"), status)
	r.GET(string([]byte{47, 104, 101, 97, 108, 116, 104}), list)
}

type joiner interface {
	Join(string, string) string
}

func unknown(r *gin.Engine, p joiner) {
	r.GET(p.Join("/ghost", "items"), list)
}

func list(c *gin.Context) {
	c.Query("limit")
	c.GetHeader("X-Trace")
}

func create(c *gin.Context) {
	c.PostForm("name")
}

func detail(c *gin.Context) {
	c.Param("id")
	c.Query("view")
}

func status(c *gin.Context) {
	c.Status(204)
}
