package main

import (
	"log"

	fiber "github.com/gofiber/fiber/v2"
)

func main() {
	app := fiber.New()

	// GET /api/register
	app.Get("/info", func(c *fiber.Ctx) error {
		msg := c.Query("sort")
		return c.SendString(msg) // => ✋ register
	})

	app.Post("/update", func(c *fiber.Ctx) error {
		msg := "Hello, World!"
		c.Cookies(/* session */ "auth")
		c.FormValue("name")
		c.Get("X-API-Key")
		c.GetRespHeader("X-Resp-Only")
		c.Vary("Origin")
		return c.SendString(msg) // => ✋ register
	})

	app.Get("/ws", websocket.New(func(c *websocket.Conn) {
		// Websocket logic
	}))

	mygroup := app.Group("/admin")
	mygroup.Get("/users", func(c *fiber.Ctx) error {
		return c.SendString(msg) // => ✋ register
	})

	v1 := mygroup.Group("/v1")
	v1.Get("/migration", func(c *fiber.Ctx) error {
		return c.SendString(msg) // => ✋ register
	})

	app.Static("/", "/public")
	v1.Static("/assets", "./public")

	// Test additional HTTP methods
	app.Put("/update-put", func(c *fiber.Ctx) error {
		return c.SendString("PUT")
	})

	app.Delete("/delete-item", func(c *fiber.Ctx) error {
		return c.SendString("DELETE")
	})

	app.Get("/geo/:ip?", func(c *fiber.Ctx) error {
		return c.SendString("geo")
	})

	// Multi-line route definition
	app.Get(
		"/multiline",
		func(c *fiber.Ctx) error {
			_ = c.Query("ml_param")
			return c.SendString("multiline")
		},
	)

	// HTTP QUERY routes (RFC 10008)
	app.Query("/query-search", func(c *fiber.Ctx) error {
		var body map[string]interface{}
		_ = c.BodyParser(&body)
		_ = c.Query("filter")
		return c.SendString("query")
	})

	app.Add(fiber.MethodQuery, "/query-method-const", func(c *fiber.Ctx) error {
		return c.SendString("add const")
	})

	app.Add("QUERY", "/query-string-verb", func(c *fiber.Ctx) error {
		return c.SendString("add string")
	})

	mygroup.Query("/query-group", func(c *fiber.Ctx) error {
		return c.SendString("group query")
	})

	log.Fatal(app.Listen(":3000"))
}
