package main

import "github.com/labstack/echo/v5"

type Config struct{ Prefix string }

// A root router named like another function's group keeps its path.
func newRouter() *echo.Echo {
	r := echo.New()
	r.Static("/rootr", "static/pub")
	return r
}

func adminRoutes(e *echo.Echo) {
	r := e.Group("/admin")
	r.GET("/stats", ping)
}

// A prefix read at run time is not guessed: the path stays as written.
func dynamic(e *echo.Echo, cfg Config) {
	dg := e.Group(cfg.Prefix + "/v1")
	dg.File("/unread.json", "files/f.json")
	dg.GET("/unreadget", ping)
}

// A helper handed a group twice serves under each prefix.
func mountTwice(tg *echo.Group) {
	tg.File("/twice.json", "files/f.json")
}

// A helper no call site hands a group keeps the path as written.
func orphan(og *echo.Group) {
	og.File("/orphan.json", "files/f.json")
}

func more(e *echo.Echo) {
	mountTwice(e.Group("/t1"))
	mountTwice(e.Group("/t2"))
}

// `api` is a group in one function and the root router, as a parameter,
// in another.
func apiRoutes(e *echo.Echo) {
	api := e.Group("/apix")
	api.GET("/health", ping)
}

func viaRoot(api *echo.Echo) {
	api.File("/viaroot.json", "files/f.json")
}

// One name bound to two groups.
func twoGroups(e *echo.Echo) {
	rg := e.Group("/ga")
	rg.File("/one.json", "files/f.json")
	rg = e.Group("/gb")
	rg.File("/two.json", "files/f.json")
}
