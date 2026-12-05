package users

import "github.com/labstack/echo/v5"

func list(c *echo.Context) error { return nil }

// Register is handed a group by main.go.
func Register(ug *echo.Group) {
	ug.GET("/users", list)
	ug.Static("/media", "static/media")
}
