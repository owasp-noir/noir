package main

import (
	"net/http"

	"github.com/gin-gonic/gin"
)

func h(c *gin.Context) { c.String(200, "ok") }

func main() {
	r := gin.New()

	// Locals read at their declaration.
	methods := []string{http.MethodGet, http.MethodPost}
	r.Match(methods, "/webhook", h)
	m := http.MethodPut
	r.Handle(m, "/config", h)

	// A copy of a local verb.
	patch := "PATCH"
	verb := patch
	r.Handle(verb, "/chain", h)

	// Package-level values from another file of the package.
	r.Match(adminMethods, "/admin", h)
	r.Handle(purgeMethod, "/purge", h)
	r.Match(sharedMethods, "/shared", h)

	// Reassigned or grown after the declaration: left unread.
	rm := "GET"
	rm = "POST"
	r.Handle(rm, "/reassigned", h)
	grown := []string{"GET"}
	grown = append(grown, "DELETE")
	r.Match(grown, "/grown", h)

	// A value from a call: left unread.
	cm := methodFor()
	r.Handle(cm, "/call", h)

	first(r)
	second(r)
	register(r, "TRACE")
	shadow(r)
	r.Run()
}

func methodFor() string { return "OPTIONS" }

// The same name bound to different verbs in two functions.
func first(r *gin.Engine) {
	op := http.MethodHead
	r.Handle(op, "/first", h)
}

func second(r *gin.Engine) {
	op := http.MethodDelete
	r.Handle(op, "/second", h)
}

// A parameter: left unread.
func register(r *gin.Engine, method string) {
	r.Handle(method, "/param", h)
}

// A local that shadows the package-level slice.
func shadow(r *gin.Engine) {
	sharedMethods := []string{"PUT"}
	r.Match(sharedMethods, "/shadowed", h)
}
