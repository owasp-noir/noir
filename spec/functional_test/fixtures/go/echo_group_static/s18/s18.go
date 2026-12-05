package s18

import "github.com/labstack/echo/v5"

func h(c *echo.Context) error { return nil }

// A package-level root assigned in one function and mounted on in another.
var g *echo.Echo

func initRoot() {
	g = echo.New()
}

func statics() {
	g.Static("/static18", "static/pub")
}

func admin() {
	g := g.Group("/admin18")
	g.GET("/stats", h)
}
