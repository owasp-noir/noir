package main

import (
	"net/http"

	"github.com/go-chi/chi/v5"
)

func ok(w http.ResponseWriter, r *http.Request) {}

func adminRouter() http.Handler {
	r := chi.NewRouter()
	r.Get("/users", ok)
	return r
}

// One-line body delegating to another router-returning function.
func apiHandler() http.Handler { return adminRouter() }

type server struct{}

func (s *server) build() http.Handler {
	r := chi.NewRouter()
	r.Get("/status", ok)
	return r
}

// A method on a local receiver of a package type.
func svcHandler() http.Handler {
	s := &server{}
	return s.build()
}

func passthrough(h http.Handler) http.Handler { return h }

func reportsRouter() http.Handler {
	r := chi.NewRouter()
	r.Get("/daily", ok)
	return r
}

// A wrapper without routes of its own: its argument is the router.
func wrapped() http.Handler {
	return passthrough(reportsRouter())
}

func billingRouter() http.Handler {
	r := chi.NewRouter()
	r.Post("/invoices", ok)
	return r
}

// The router is held in a local first.
func viaVar() http.Handler {
	h := billingRouter()
	return h
}

func featureRouter() http.Handler {
	r := chi.NewRouter()
	r.Get("/flags", ok)
	return r
}

// Several returns: a parameter is unknown, NotFoundHandler has no routes,
// featureRouter is the one that registers them.
func switched(fallback http.Handler, off bool) http.Handler {
	if fallback != nil {
		return fallback
	} else if off {
		return http.NotFoundHandler()
	}
	return featureRouter()
}

// The delegate is declared in another file of the package.
func ordersHandler() http.Handler {
	return ordersRouter()
}

func main() {
	r := chi.NewRouter()
	r.Get("/health", ok)
	r.Mount("/admin", apiHandler())
	r.Mount("/svc", svcHandler())
	r.Mount("/reports", wrapped())
	r.Mount("/billing", viaVar())
	r.Mount("/feature", switched(nil, false))
	r.Mount("/orders", ordersHandler())
	http.ListenAndServe(":8080", r)
}
