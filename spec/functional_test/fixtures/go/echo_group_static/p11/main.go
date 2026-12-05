package p11

import "github.com/labstack/echo/v5"

func h(c *echo.Context) error { return nil }

// Declared as one group here and reassigned by another file's init: the
// mount's prefix is not certain, so its path stays as written.
var api = echo.New().Group("/decl11")

func use() {
	api.File("/f11.json", "files/f.json")
	api.GET("/g11", h)
}
