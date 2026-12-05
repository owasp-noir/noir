package p10

import "github.com/labstack/echo/v5"

func reset(e *echo.Echo) {
	api = e.Group("/alt10")
}
