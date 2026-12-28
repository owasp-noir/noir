package main

import (
	web "net/http"

	"github.com/labstack/echo/v4"
)

const prefix = "filter_"

func dispatch(c echo.Context) error {
	switch m := c.Request().Method; {
	case m == "POST", m == "PUT":
		_ = c.FormValue("item")
		return nil
	case m == web.MethodGet:
		_ = c.QueryParam("page")
		return nil
	}
	_ = c.QueryParam("other")
	return nil
}

func first(c echo.Context) error {
	switch {
	case c.QueryParam("flag") != "":
		_ = c.QueryParam("variant")
	case c.Request().Method == "GET":
		_ = c.QueryParam("view")
	default:
		_ = c.QueryParam("edit")
	}
	return nil
}

func compare(c echo.Context) error {
	isGet := c.Request().Method == "GET"
	switch isGet {
	case true:
		_ = c.QueryParam("read")
	case false:
		_ = c.FormValue("write")
	}
	return nil
}

func indexes(c echo.Context) error {
	headers := c.Request().Header
	for _, key := range []string{"X-A", "X-B"} {
		_ = headers[key]
	}
	return nil
}

func alias(c echo.Context) error {
	fields := []string{"name", "email"}
	for _, field := range fields {
		key := prefix + field
		_ = c.FormValue(key)
	}
	return nil
}

func mixed(c echo.Context) error {
	switch {
	case c.Request().Method == web.MethodGet:
		for _, k := range []string{"q", "page"} {
			_ = c.QueryParam(k)
		}
	default:
		_ = c.FormValue("body")
	}
	return nil
}

func shadow(c echo.Context) error {
	for _, key := range []string{"hidden"} {
		_ = key
		key := "local"
		_ = c.QueryParam(key)
	}
	return nil
}

func main() {
	app := echo.New()
	app.GET("/dispatch", dispatch)
	app.POST("/dispatch", dispatch)
	app.GET("/first", first)
	app.POST("/first", first)
	app.GET("/compare", compare)
	app.POST("/compare", compare)
	app.GET("/rangequery", func(c echo.Context) error {
		for _, key := range [2]string{"term", "lang"} {
			_ = c.QueryParams().Get(key)
		}
		return nil
	})
	app.GET("/indexes", indexes)
	app.POST("/alias", alias)
	app.GET("/mixed", mixed)
	app.POST("/mixed", mixed)
	app.GET("/shadow", shadow)
}
