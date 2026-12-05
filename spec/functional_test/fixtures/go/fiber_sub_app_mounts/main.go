package main

import "github.com/gofiber/fiber/v3"

const Root = "/root"

func h(c fiber.Ctx) error { return nil }

func auth(c fiber.Ctx) error { return c.Next() }

// The same local name in two functions, each mounted at its own prefix.
func mountOrders(app *fiber.App) {
	sub := fiber.New()
	sub.Get("/list", h)
	app.Use("/orders", sub)
}

func mountCarts(app *fiber.App) {
	sub := fiber.New()
	sub.Get("/list", h)
	app.Use("/carts", sub)
}

func newReports() *fiber.App {
	r := fiber.New()
	r.Get("/daily", h)
	return r
}

func main() {
	app := fiber.New()
	app.Get("/health", h)

	shop := fiber.New()
	shop.Get("/items", h)
	app.Use("/shop", shop)

	// The inner mount is written before the outer one.
	leaf := fiber.New()
	mid := fiber.New()
	leaf.Get("/leaf", h)
	mid.Get("/mid", h)
	mid.Use("/b", leaf)
	app.Use("/a", mid)

	api := app.Group("/api")
	api.Get("/ping", h)
	svc := fiber.New()
	svc.Get("/status", h)
	api.Use("/svc", svc)

	admin := fiber.New()
	users := admin.Group("/users")
	users.Get("/:id", h)
	admin.Group("/roles").Get("/all", h)
	app.Use("/admin", admin)

	mountOrders(app)
	mountCarts(app)

	docs := fiber.New()
	docs.Get("/v", h)
	app.Use(Root+"/docs", docs)

	// Fiber mounts a sub-app under the first prefix only.
	multi := fiber.New()
	multi.Get("/q", h)
	app.Use([]string{"/first", "/second"}, multi)

	// A middleware, not a sub-app: nothing is mounted.
	app.Use("/private", auth)
	app.Get("/open", h)

	app.Use("/reports", newReports())
	app.Use("/billing", NewBilling())
	app.Use("/wallet", wallet)
}
