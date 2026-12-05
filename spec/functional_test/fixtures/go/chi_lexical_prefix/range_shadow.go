package main

import (
	"net/http"

	"github.com/go-chi/chi/v5"
)

// The loop variable shadows the package constant: the routes are served at
// /l1 and /l2, never under /rv.
const rv = "/rv"

func registerRangeShadow(r chi.Router) {
	for _, rv := range []string{"/l1", "/l2"} {
		r.Get(rv+"/loop", rangeShadowHandler)
	}
}

func rangeShadowHandler(w http.ResponseWriter, _ *http.Request) {}
