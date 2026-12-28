package main

import (
	web "net/http"

	"github.com/labstack/echo/v4"
)

const writeMethod = "POST"

type Input struct {
	Label string `json:"label"`
}

func early(c echo.Context) error {
	if c.Request().Method == web.MethodGet {
		_ = c.QueryParam("page")
		return nil
	}
	_ = c.FormValue("title")
	return nil
}

func choose(c echo.Context) error {
	method := c.Request().Method
	switch method {
	case "GET", "HEAD":
		_ = c.QueryParam("sort")
	case web.MethodDelete:
		_ = c.QueryParam("unused")
	default:
		_ = c.FormValue("bodyField")
	}
	return nil
}

func compound(c echo.Context) error {
	req := c.Request()
	if req.Method == "POST" && c.QueryParam("test") != "" {
		_ = c.FormValue("name")
	} else {
		_ = c.QueryParam("fallback")
	}
	return nil
}

func unknown(c echo.Context) error {
	other := struct{ Method string }{c.QueryParam("mode")}
	if other.Method == "GET" {
		_ = c.QueryParam("first")
	} else {
		_ = c.QueryParam("second")
	}
	return nil
}

func alias(c echo.Context) error {
	r := c
	if m := r.Request().Method; !(m == "POST") {
		_ = c.QueryParam("search")
	} else {
		_ = c.FormValue("save")
	}
	return nil
}

func binding(c echo.Context) error {
	if c.Request().Method == writeMethod {
		var input Input
		_ = c.Bind(&input)
	} else {
		_ = c.QueryParam("list")
	}
	return nil
}

func changed(c echo.Context) error {
	c.Request().Method = c.QueryParam("override")
	if c.Request().Method == "GET" {
		_ = c.QueryParam("after")
	}
	return nil
}

func main() {
	app := echo.New()
	app.GET("/early", early)
	app.POST("/early", early)
	app.GET("/choose", choose)
	app.POST("/choose", choose)
	app.GET("/inline", func(c echo.Context) error {
		if "GET" != c.Request().Method {
			_ = c.QueryParam("other")
		} else {
			_ = c.QueryParam("visible")
		}
		return nil
	})
	app.GET("/compound", compound)
	app.POST("/compound", compound)
	app.GET("/unknown", unknown)
	app.GET("/alias", alias)
	app.POST("/alias", alias)
	app.GET("/binding", binding)
	app.POST("/binding", binding)
	app.POST("/changed", changed)
}
