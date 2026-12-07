package main

import "github.com/labstack/echo/v4"

func main() {
	e := echo.New()
	e.File("/", "assets/index.html")
	e.File("/favicon.ico", "assets/favicon.ico")
	e.Logger.Fatal(e.Start(":8080"))
}
