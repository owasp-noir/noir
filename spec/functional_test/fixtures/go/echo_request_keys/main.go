package main

import "github.com/labstack/echo/v4"

func readKey(c echo.Context, key string) {
	_ = c.QueryParam(key)
}

func relay(c echo.Context, part string) {
	readHeader(c, "X-" + part)
}

func readHeader(c echo.Context, key string) {
	_ = c.Request().Header.Get(key)
}

func main() {
	app := echo.New()
	app.GET("/agent", func(c echo.Context) error {
		_ = c.Request().UserAgent()
		return nil
	})
	app.GET("/referrer", func(c echo.Context) error {
		req := c.Request()
		_ = req.Referer()
		return nil
	})
	app.GET("/cookies", func(c echo.Context) error {
		_ = c.Request().CookiesNamed("theme")
		return nil
	})
	app.GET("/helper", func(c echo.Context) error {
		readKey(c, "page")
		return nil
	})
	app.GET("/forward", func(c echo.Context) error {
		relay(c, "Trace")
		return nil
	})
	app.GET("/alias", func(c echo.Context) error {
		key := "sort"
		readKey(c, key)
		return nil
	})
	app.GET("/dynamic", func(c echo.Context) error {
		readKey(c, c.QueryParam("name"))
		return nil
	})
	app.GET("/ignored", func(c echo.Context) error {
		readKey(c, "")
		return nil
	})
}
