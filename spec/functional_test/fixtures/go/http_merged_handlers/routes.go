package app

import "net/http"

func NewPrimaryRouter() *http.ServeMux {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /status", primaryStatus)
	return mux
}

func NewSecondaryRouter() *http.ServeMux {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /status", secondaryStatus)
	return mux
}

func NewMirrorRouter() *http.ServeMux {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /status", secondaryStatus)
	return mux
}
