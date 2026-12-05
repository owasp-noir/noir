package s11

import "github.com/labstack/echo/v5"

func h(c *echo.Context) error { return nil }

// A package-level group whose name another function binds to a local
// group: the mount's prefix is not certain, so its path stays as written.
var api *echo.Group

func setup(e *echo.Echo) {
	api = e.Group("/pkg11")
}

func usePkg() {
	api.File("/pkgfile11.json", "files/f.json")
}

func local(e *echo.Echo) {
	api := e.Group("/local11")
	api.GET("/l", h)
}
