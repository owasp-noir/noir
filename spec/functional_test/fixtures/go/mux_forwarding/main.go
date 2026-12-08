package main

import (
	"net/http"

	"github.com/gorilla/mux"
)

func bridge(router *mux.Router, path string, handler http.Handler, methods ...string) {
	router.Handle("/v1"+path, handler).Methods(methods...)
	router.Handle("/legacy"+path, handler).Methods(methods...)
}

func main() {
	router := mux.NewRouter()
	serve := http.HandlerFunc(handler)
	register := func(path string, handler http.Handler, methods ...string) {
		bridge(router, path, handler, methods...)
	}
	register("/one", serve, http.MethodGet, "HEAD")

	api := router.PathPrefix("/service").Subrouter()
	bridge(api, "/two", serve, http.MethodPost)

	{
		register := func(path string, handler http.Handler, methods ...string) {}
		register("/not-a-route", serve, http.MethodGet)
	}
}

func handler(w http.ResponseWriter, r *http.Request) {}
