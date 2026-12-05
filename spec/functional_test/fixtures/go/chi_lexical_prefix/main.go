package main

import (
	"net/http"

	"example.com/chi-lexical-prefix/cfg"
	"github.com/go-chi/chi/v5"
)

func statusHandler(w http.ResponseWriter, r *http.Request) {}

func main() {
	r := chi.NewRouter()
	// The runtime base is not read; the literal after it is kept.
	base := cfg.Load().BasePath + "/v1"
	r.Route(base, func(r chi.Router) {
		r.Get("/status", statusHandler)
	})
	registerVariants(r)
	registerRangeShadow(r)
	http.ListenAndServe("127.0.0.1:8080", r)
}
