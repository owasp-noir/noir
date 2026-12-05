package s16

import "github.com/labstack/echo/v5"

func h(c *echo.Context) error { return nil }

// A package-level root router: another function's local `e` group does
// not prefix its mounts.
var e = echo.New()

func Run() {
	e.Static("/pub16", "static/pub")
	e.File("/root16.json", "files/f.json")
	v1(e)
}

func v1(x *echo.Echo) {
	e := x.Group("/v1")
	e.GET("/users16", h)
}
