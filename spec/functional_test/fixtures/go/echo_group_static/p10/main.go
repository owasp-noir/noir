package p10

import "github.com/labstack/echo/v5"

func h(c *echo.Context) error { return nil }

// Another file of the package assigns `api` a different group: the
// mount's prefix is not certain, so its path stays as written.
var api *echo.Group

func setup(e *echo.Echo) {
	api = e.Group("/pkg10")
}

func use() {
	api.File("/f10.json", "files/f.json")
	api.GET("/g10", h)
}
