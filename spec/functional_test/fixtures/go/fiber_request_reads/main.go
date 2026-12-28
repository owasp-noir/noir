package main

import (
	web "net/http"

	"github.com/gofiber/fiber/v2"
)

type Settings struct{}

func (Settings) Query(string) string   { return "" }
func (Settings) Get(string) string     { return "" }
func (Settings) BodyParser(any) error { return nil }

type Filter struct {
	Name string `query:"name" json:"title" reqHeader:"X-Name" cookie:"id"`
}

const prefix = "X-"

func early(c *fiber.Ctx) error {
	if c.Method() == web.MethodGet {
		_ = c.Query("page")
		return nil
	}
	_ = c.FormValue("title")
	return nil
}

func choose(c *fiber.Ctx) error {
	method := c.Method()
	switch method {
	case "GET", "HEAD":
		_ = c.Query("sort")
	case web.MethodDelete:
		_ = c.Query("unused")
	default:
		_ = c.FormValue("bodyField")
	}
	return nil
}

func headers(c *fiber.Ctx) error {
	r := c
	_, _ = r.Get("X-A"), r.Get("X-B", "none")
	return nil
}

func key(c *fiber.Ctx) error {
	key := prefix + "Trace"
	_ = c.Get(key)
	return nil
}

func typed(c *fiber.Ctx) error {
	limit := "limit"
	_ = c.QueryInt(limit, 10)
	_ = c.QueryBool(`active`)
	_ = c.QueryFloat("r" + "atio")
	return nil
}

func method(c *fiber.Ctx) error {
	cookie := c.Cookies
	_ = cookie("session", "guest")
	return nil
}

func collections(c *fiber.Ctx) error {
	q := c.Queries()
	q["write"] = ""
	_ = q["read"]
	_ = c.GetReqHeaders()["X-Map"]
	return nil
}

func shadow(c *fiber.Ctx) error {
	_ = c.Query("keep")
	{
		c := Settings{}
		_ = c.Get("private")
		_ = c.Query("db")
		_ = c.BodyParser(nil)
	}
	return nil
}

func dynamic(c *fiber.Ctx) error {
	_ = c.Query("part-" + c.Get("X-Key"))
	return nil
}

func form(c *fiber.Ctx) error {
	read := c.FormValue
	_ = read("field")
	_, _ = c.FormFile(
		"file",
	)
	return nil
}

func parsers(c *fiber.Ctx) error {
	var filter Filter
	_ = c.QueryParser(
		&filter,
	)
	_ = c.ReqHeaderParser(&filter)
	_ = c.CookieParser(&filter)
	return nil
}

func body(c *fiber.Ctx) error {
	parse := c.BodyParser
	var filter Filter
	_ = parse(&filter)
	return nil
}

func opaque(c *fiber.Ctx) error {
	var raw map[string]any
	_ = c.BodyParser(&raw)
	return nil
}

func setter(c *fiber.Ctx) error {
	c.Method(c.Query("verb"))
	if c.Method() == "GET" {
		_ = c.Query("override")
	}
	return nil
}

func main() {
	app := fiber.New()
	app.Get("/early", early)
	app.Post("/early", early)
	app.Get("/choose", choose)
	app.Post("/choose", choose)
	app.Get("/inline", func(c *fiber.Ctx) error {
		if "GET" != c.Method() {
			_ = c.Query("other")
		} else {
			_ = c.Query("visible")
		}
		return nil
	})
	app.Get("/headers", headers)
	app.Get("/key", key)
	app.Get("/typed", typed)
	app.Get("/method", method)
	app.Get("/collections", collections)
	app.Get("/shadow", shadow)
	app.Get("/text", func(c *fiber.Ctx) error {
		_ = `c.Query("text") c.Get("log") c.BodyParser(&dst)`
		_ = c.Cookies(`actual`)
		return nil
	})
	app.Get("/dynamic", dynamic)
	app.Post("/form", form)
	app.Get("/parsers", parsers)
	app.Post("/body", body)
	app.Post("/opaque", opaque)
	app.Post("/setter", setter)
}
