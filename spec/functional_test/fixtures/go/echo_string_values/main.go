package main

import "github.com/labstack/echo/v4"

func main() {
	e := echo.New()
	split(e)
	const a, b = "/first", "/second"
	e.GET(a, handler)
	e.GET(b, handler)
	prefix := "/old"
	derived := prefix + "/copied"
	prefix = "/new"
	e.GET(derived, handler)
	_ = prefix
}

func handler(c echo.Context) error {
	_ = c.QueryParam("search")
	return nil
}
