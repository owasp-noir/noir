package main

import "github.com/gofiber/fiber/v3"

func NewBilling() *fiber.App {
	b := fiber.New()
	b.Post("/charge", h)
	return b
}

var wallet = fiber.New()

func init() { wallet.Get("/balance", h) }
