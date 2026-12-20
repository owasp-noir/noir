package main

import "net/http"

func main() {
	http.HandleFunc("GET /live", live)
}

func live(http.ResponseWriter, *http.Request) {}
