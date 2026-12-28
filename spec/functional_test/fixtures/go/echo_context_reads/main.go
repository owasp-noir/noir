package main

import "github.com/labstack/echo/v4"

func routes() *echo.Echo {
	r := echo.New()
	r.Match([]string{"GET", "POST"}, "/shared", shared)
	r.GET("/inline", func(c echo.Context) error {
		example := `example:
c.QueryParam("ghost")
c.Request().Header.Get("X-Ghost")`
		_ = example
		c.Request().Header["X-Write"] = nil
		c.Request().Form = make(map[string][]string)
		c.Request().Form["write"] = nil
		key := c.QueryParam("selector")
		_ = c.QueryParam(key)
		_ = c.QueryParam("prefix" + key)
		result := c.QueryParam(
			/* key */ `raw`,
		) + c.QueryParam("say\"hi") + c.QueryParam("\x71")
		if c.Request().Header["X-Check"] == nil {
			for _, value := range c.Request().Header.Values("X-Many") {
				result += value
			}
		}
		return c.String(200, result)
	})
	local := func(c echo.Context) error {
		_ = c.QueryParam("own")
		return nil
	}
	r.GET("/local", local)
	unused := func(c echo.Context) error {
		_ = c.QueryParam("ghost")
		return nil
	}
	_ = unused
	r.POST("/aliases", aliases)
	r.GET("/lookup", func(c echo.Context) error {
		get := c.QueryParam
		_ = get("term")
		_ = store.QueryParam("internal")
		return nil
	})
	return r
}

func main() { routes() }
