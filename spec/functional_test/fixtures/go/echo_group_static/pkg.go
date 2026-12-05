package main

import "github.com/labstack/echo/v5"

// A package-level group bound in one function and used in another.
var pg *echo.Group

func setup(e *echo.Echo) {
	pg = e.Group("/pkg")
}

func usePkg() {
	pg.GET("/pkgget", ping)
	pg.File("/pkgfile.json", "files/f.json")
}
