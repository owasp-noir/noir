package main

import (
	"net/http"

	"example.com/matchvar/apiconst"
	"github.com/labstack/echo/v5"
)

// Read: one package-level binding of verb literals or http.MethodX.
var writeMethods = []string{http.MethodPost, http.MethodPut, http.MethodDelete}

var formMethods = []string{"GET", "POST"}

// Not read: not a slice literal. Spreading writeMethods leaves it read.
var allWrite = append([]string{http.MethodPatch}, writeMethods...)

// Not read: changed in a function.
var mutableMethods = []string{http.MethodGet}

// Not read: shadowed by a local in the calling function.
var shadowMethods = []string{http.MethodGet}

// Not read: an element that is not a verb literal.
var customVerb = "PURGE"
var mixedMethods = []string{http.MethodGet, customVerb}

// Not read: Match on a value that is no Echo router (m12).
var pats = []string{http.MethodGet}

type Matcher struct{}

func (Matcher) Match(a []string, s string, f interface{}) bool { return true }

var m Matcher

func init() {
	mutableMethods = append(mutableMethods, http.MethodPost)
}

func ok(c *echo.Context) error {
	return c.String(http.StatusOK, "ok")
}

func updateConfig(c *echo.Context) error {
	return c.String(http.StatusOK, "config")
}

func registerShadow(e *echo.Echo) {
	shadowMethods := []string{http.MethodPatch}
	e.Match(shadowMethods, "/shadow", ok)
}

func main() {
	e := echo.New()

	admin := e.Group("/admin")
	admin.Match(writeMethods, "/config", updateConfig)
	deep := admin.Group("/deep")
	deep.Match(writeMethods, "/x", ok)

	e.Match(formMethods, "/form", ok)
	e.Match(writeMethods, "/bulk", ok)
	e.Match(siblingMethods, "/sibling", ok)

	e.Match(mutableMethods, "/mutable", ok)
	e.Match(mixedMethods, "/mixed", ok)
	e.Match(allWrite, "/append", ok)
	e.Match(tweakedMethods, "/tweaked", ok)
	e.Match(apiconst.WriteVerbs, "/external", ok)
	registerShadow(e)
	m.Match(pats, "/fake12", ok)

	e.Match([]string{http.MethodGet, http.MethodPost}, "/inline", ok)
	e.GET("/health", ok)

	e.Start(":8080")
}
