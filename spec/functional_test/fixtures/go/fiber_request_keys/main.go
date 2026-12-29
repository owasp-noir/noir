package main

import "github.com/gofiber/fiber/v3"

func readKey(c fiber.Ctx, key string) {
	_ = c.Query(key)
}

func readForm(c fiber.Ctx, key string) {
	_ = c.Request().PostArgs().Peek(key)
}

func passthrough(c fiber.Ctx) error { return c.Next() }

func main() {
	app := fiber.New()
	app.Get("/agent", func(c fiber.Ctx) error {
		_ = c.Request().Header.UserAgent()
		return nil
	})
	app.Post("/content", func(c fiber.Ctx) error {
		h := &c.Request().Header
		_ = h.ContentType()
		return nil
	})
	app.Get("/referrer", func(c fiber.Ctx) error {
		req := c.Request()
		_ = req.Header.Referer()
		return nil
	})
	app.Get("/peek", func(c fiber.Ctx) error {
		_ = c.Request().Header.Peek("X-Trace")
		return nil
	})
	app.Get("/multi", func(c fiber.Ctx) error {
		_ = c.Request().URI().QueryArgs().PeekMulti("category")
		return nil
	})
	app.Get("/cookie", func(c fiber.Ctx) error {
		_ = c.Request().Header.Cookie("sid")
		return nil
	})
	app.Get("/query", func(c fiber.Ctx) error {
		q := c.RequestCtx().QueryArgs()
		_ = q.Peek("term")
		return nil
	})
	app.Get("/flag", func(c fiber.Ctx) error {
		_ = c.RequestCtx().QueryArgs().Has("debug")
		return nil
	})
	app.Post("/form", func(c fiber.Ctx) error {
		_ = c.Request().PostArgs().Peek("token")
		return nil
	})
	app.Post("/form-list", func(c fiber.Ctx) error {
		_ = c.RequestCtx().PostArgs().PeekMulti("ids")
		return nil
	})
	app.Get("/fast-header", func(c fiber.Ctx) error {
		_ = c.RequestCtx().Request.Header.Peek("X-Fast")
		return nil
	})
	app.Get("/constant", func(c fiber.Ctx) error {
		const key = "prefix"
		_ = c.Request().Header.Peek(key + "-id")
		return nil
	})
	app.Get("/response", func(c fiber.Ctx) error {
		_ = c.Response().Header.Peek("X-Response")
		_ = c.Response().Header.ContentType()
		return nil
	})
	app.Get("/write", func(c fiber.Ctx) error {
		c.Request().Header.Set("X-Internal", "yes")
		return nil
	})
	app.Get("/local", func(c fiber.Ctx) error {
		q := c.RequestCtx().QueryArgs()
		q = c.Request().PostArgs()
		_ = q.Peek("item")
		return nil
	})
	app.Get("/dynamic", func(c fiber.Ctx) error {
		_ = c.Request().Header.Peek(c.Query("field"))
		return nil
	})
	app.Get("/saved", func(c fiber.Ctx) error {
		read := c.Request().Header.Peek
		_ = read("X-Saved")
		return nil
	})
	app.Get("/helper", func(c fiber.Ctx) error {
		readKey(c, "tag")
		return nil
	})
	app.Get("/second", func(c fiber.Ctx) error {
		readKey(c, "author")
		return nil
	})
	app.Post("/helper-form", passthrough, func(c fiber.Ctx) error {
		readForm(c, "subject")
		return nil
	})
}
