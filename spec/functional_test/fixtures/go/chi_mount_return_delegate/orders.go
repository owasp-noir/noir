package main

import (
	"net/http"

	"github.com/go-chi/chi/v5"
)

func ordersRouter() http.Handler {
	r := chi.NewRouter()
	r.Get("/", ok)
	r.Delete("/{orderID}", ok)
	return r
}
