package main

import (
	"net/http"

	"github.com/go-chi/chi/v5"
)

func byArticle(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_ = chi.URLParam(r, "id")
		_ = chi.URLParam(r, "slug")
		next.ServeHTTP(w, r)
	})
}

func inspect(r *http.Request) {
	_ = r.UserAgent()
}

func main() {
	app := chi.NewRouter()
	app.With(byArticle).Get("/articles/{slug:[a-z-]+}", func(w http.ResponseWriter, r *http.Request) {
		_ = r.Header.Get("Accept")
	})
	app.With(byArticle).Get("/posts/{id}", func(w http.ResponseWriter, r *http.Request) {
		_ = r.URL.Query().Get("q")
	})
	app.With(byArticle).Get("/all", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(204)
	})
	app.With(byArticle).Get("/prefix/{idLong}", func(w http.ResponseWriter, r *http.Request) {
		_ = chi.URLParam(r, "idLong")
	})
	app.With(byArticle).Get("/both/{id}/{slug}", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(204)
	})
	app.With(byArticle).Get("/scoped/{id:[0-9]{2}}", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(204)
	})
	app.With(byArticle).Get("/static", func(w http.ResponseWriter, r *http.Request) {
		_ = r.Header.Get("id")
	})
	app.Get("/agent", func(w http.ResponseWriter, r *http.Request) {
		_ = r.UserAgent()
	})
	app.Get("/referrer", func(w http.ResponseWriter, r *http.Request) {
		req := r
		_ = req.Referer()
	})
	app.Get("/cookie", func(w http.ResponseWriter, r *http.Request) {
		_ = r.CookiesNamed("theme")
	})
	app.Get("/clone", func(w http.ResponseWriter, r *http.Request) {
		_ = r.Clone(r.Context()).UserAgent()
	})
	app.Get("/other", func(w http.ResponseWriter, r *http.Request) {
		req := &http.Request{}
		_ = req.UserAgent()
	})
	app.Get("/duplicate", func(w http.ResponseWriter, r *http.Request) {
		_ = r.Referer()
		_ = r.Header.Get("Referer")
	})
	app.Get("/helper", func(w http.ResponseWriter, r *http.Request) {
		inspect(r)
	})
}
