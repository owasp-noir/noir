package legacy

import "github.com/gofiber/fiber/v2"

func h(c *fiber.Ctx) error { return nil }

// Fiber v2 `Mount`, with the same local names in two functions.
func first() {
	app := fiber.New()
	micro := fiber.New()
	micro.Get("/one", h)
	app.Mount("/m1", micro)
}

func second() {
	app := fiber.New()
	micro := fiber.New()
	micro.Get("/two", h)
	app.Mount("/m2", micro)
}
