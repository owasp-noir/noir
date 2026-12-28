package main

import (
	web "net/http"

	"github.com/gofiber/fiber/v2"
)

func choose(c *fiber.Ctx) error {
	switch {
	default:
		_ = c.Query("other")
	case c.Method() == web.MethodGet:
		_ = c.Query("name")
	case c.Method() == web.MethodPost:
		_ = c.FormValue("title")
	}
	return nil
}

func early(c *fiber.Ctx) error {
	isRead := c.Method() == "GET"
	if isRead || c.Query("mode") != "" {
		_ = c.Query("list")
		return nil
	}
	_ = c.FormValue("create")
	return nil
}

func skip(c *fiber.Ctx) error {
	switch {
	case c.Method() == "GET":
		_ = c.Query("page")
		fallthrough
	case c.Query("check") != "":
		_ = c.Query("shared")
	default:
		_ = c.Query("fallback")
	}
	return nil
}

func flags(c *fiber.Ctx) error {
	for _, key := range []string{"preview", "public"} {
		_ = c.QueryBool(key)
	}
	return nil
}

func sessions(c *fiber.Ctx) error {
	read := c.Cookies
	for _, key := range []string{"sid", "locale"} {
		_ = read(key, "")
	}
	return nil
}

func mapkeys(c *fiber.Ctx) error {
	q := c.Queries()
	for _, key := range []string{"sort", "filter"} {
		_ = q[key]
	}
	return nil
}

func header(c *fiber.Ctx) error {
	for _, field := range []string{"A", "B", "A"} {
		_ = c.Get("X-" + field)
	}
	return nil
}

func overwritten(c *fiber.Ctx) error {
	for _, field := range []string{"skip"} {
		field = "current"
		_ = c.Query(field)
	}
	return nil
}

func unknown(c *fiber.Ctx) error {
	for _, field := range c.GetReqHeaders() {
		_ = c.Query(field[0])
	}
	_ = c.Query("visible")
	return nil
}

func main() {
	app := fiber.New()
	app.Get("/choose", choose)
	app.Post("/choose", choose)
	app.Get("/early", early)
	app.Post("/early", early)
	app.Get("/skip", skip)
	app.Post("/skip", skip)
	app.Get("/flags", flags)
	app.Get("/sessions", sessions)
	app.Get("/mapkeys", mapkeys)
	app.Get("/header", header)
	app.Get("/overwritten", overwritten)
	app.Get("/unknown", unknown)
}
