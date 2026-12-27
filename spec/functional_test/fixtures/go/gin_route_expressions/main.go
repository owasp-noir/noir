package main

import (
	"fmt"
	"net/http"
	p "path"
	"strings"

	api "example.com/expr/handlers"
	"example.com/expr/paths"
	"github.com/gin-gonic/gin"
)

func main() {
	router := gin.New()
	g := router.Group(p.Join("/api", "v1")).Group("/admin")
	g.Handle(http.MethodPut, paths.Users+"/:id", api.Update)
	g.Match([]string{"GET", "POST"}, paths.Users, api. /* users */ List)
	name := "User"
	g.GET(fmt.Sprintf("/v%02d/%s", 3, strings.ToLower(name)), api.Version)
}
