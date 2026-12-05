package main

import (
	"github.com/labstack/echo/v5"

	"example.com/groupstatic/lib"
	"example.com/groupstatic/users"
)

func ping(c *echo.Context) error { return nil }

type core struct{ E *echo.Echo }

type app struct{ core *core }

// A value with a File method that mounts nothing.
type store struct{}

func (store) File(a, b string) error { return nil }

func main() {
	e := echo.New()

	// #4124: a group's mounts take its prefix, like its verbs.
	g := e.Group("/api")
	g.Static("/docs", "public/docs")
	g.File("/openapi.json", "files/openapi.json")
	g.GET("/ping", ping)

	// Nested group.
	v2 := e.Group("/v2")
	adm := v2.Group("/admin")
	adm.Static("/assets", "static/nested")
	adm.File("/nested.json", "files/f.json")

	// Inline group chain.
	e.Group("/inline").Static("/s", "static/inline")
	e.Group("/inline").File("/robots.txt", "files/f.json")

	// Groups handed to helpers, in this package and another.
	mountDocs(e.Group("/h"))
	users.Register(e.Group("/grp"))

	// The root router has no prefix.
	e.Static("/pub", "static/pub")
	e.File("/root.json", "files/f.json")

	// Root routers reached through struct fields keep the path as written.
	srv := lib.NewServer()
	srv.Echo.Static("/s1", "static/a")
	srv.Echo.File("/s2.json", "files/f.json")
	s := &app{core: &core{E: e}}
	s.core.E.Static("/f3", "static/a")

	setup(e)
	usePkg()

	var api store
	api.File("/fake.json", "files/f.json")
}

func mountDocs(hg *echo.Group) {
	hg.Static("/hd", "static/h")
	hg.GET("/hping", ping)
}
