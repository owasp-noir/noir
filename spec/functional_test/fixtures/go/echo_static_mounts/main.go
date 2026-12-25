package main

import "github.com/labstack/echo/v4"

func main() {
	e := echo.New()
	left := e.Group("/left")
	right := e.Group("/right")
	left.Static("/doc", "a"); right.Static("/doc", "b")
	const name, target = "/manual", "a/one.txt"
	right.File(name, target)
	left.File("/literal", "b/two.txt")
}
