package main

import "net/http"

const headerPrefix = `X-`
const headerKey = headerPrefix + "ID"

func handler(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	q.Has(`filter`)
	q["write"] = nil
	r.Header.Get(headerKey)
	r.PathValue("id")
	r.FormValue("mixed")
	r.Form["write"] = nil
	if r.Method == "GET" || r.Method == "HEAD" {
		r.URL.Query().Get("search")
	}
	if r.Method == "POST" {
		r.PostFormValue("post")
	}
	read := func() { r.Cookie("session") }
	read()
	unused := func() { r.Cookie("unused") }
	_ = unused
	example := `r.Header.Get("ghost")`
	_ = example
	var response http.Response
	response.Header.Get("response-only")
}

func main() {
	local := func(w http.ResponseWriter, r *http.Request) { r.Header.Get("X-Local") }
	http.HandleFunc("GET /local", local)
	http.HandleFunc("GET /reads/{id}", handler)
	http.HandleFunc("POST /reads/{id}", handler)
	http.HandleFunc("GET /inline", func(w http.ResponseWriter, r *http.Request) {
		if r.Method == "POST" {
			r.Cookie("wrong-method")
		}
		r.Header.Get("X-Inline")
	})
}
