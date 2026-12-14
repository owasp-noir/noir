package main

import (
	"net/http"

	"github.com/gorilla/mux"
)

func main() {
	r := mux.NewRouter()

	// Router.NewRoute() builder chain (issue #4377).
	r.NewRoute().
		Path("/reports/{id:[0-9]+}").
		Methods("GET").
		HandlerFunc(getReport)

	// Matchers before the path, Handler instead of HandlerFunc.
	r.NewRoute().Methods("POST").Path("/exports/{id}").Name("export").Handler(http.HandlerFunc(getReport))

	// NewRoute on a subrouter takes its prefix.
	api := r.PathPrefix("/api").Subrouter()
	api.NewRoute().Path("/jobs").Methods("GET", "DELETE").HandlerFunc(getReport)

	// Path templates on one route join: this serves /docs/latest.
	r.NewRoute().PathPrefix("/docs").Path("/latest").Methods("GET").HandlerFunc(getReport)

	// No handler is registered, so nothing is served here.
	r.NewRoute().Path("/unused").Methods("GET").Name("unused")

	_ = http.ListenAndServe(":8080", r)
}

func getReport(w http.ResponseWriter, r *http.Request) {}
