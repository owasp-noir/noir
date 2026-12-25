package main

import "github.com/labstack/echo/v4"

func shared(c echo.Context) error {
	result := c.FormValue("mixed")
	if _, err := c.Cookie("first"); err == nil && c.Request().Header.Get("X-Trace") != "" {
		result += "cookie"
	}
	if _, err := c.Cookie(`second`); err == nil && c.QueryParams().Has("flag") {
		result += "flag"
	}
	if ids := c.Request().URL.
		Query()["ids"]; len(ids) > 0 {
		result += ids[0]
	}
	return c.String(200, result)
}
