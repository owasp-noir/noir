package main

import (
	"net/http"
	"github.com/go-chi/chi/v5"
)

const headerKey = `X-Key`

func handler(w http.ResponseWriter, r *http.Request) {
	chi.URLParam(r, "id")
	headers := r.Header
	headers.Get(headerKey)
	for _, key := range [2]string{`Accept`, `Range`} {
		r.Header.Get(key)
	}
	switch r.Method {
	case "GET":
		const queryKey = "filter"
		r.URL.Query().Get(queryKey)
	case "POST":
		r.PostFormValue("payload")
	default:
		r.Cookie("wrong-method")
	}
	unused := func() { r.Cookie("unused") }
	_ = unused
	r.Form["write"] = nil
	example := `r.Cookie("ghost")`
	_ = example
}

func main() {
	r := chi.NewRouter()
	local := func(w http.ResponseWriter, r *http.Request) { r.Cookie("local") }
	r.Get("/local", local)
	r.Get("/items/{id}", handler)
	r.Post("/items/{id}", handler)
}
