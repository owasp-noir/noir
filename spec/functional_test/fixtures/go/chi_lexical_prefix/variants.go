package main

import (
	"net/http"

	"example.com/chi-lexical-prefix/cfg"
	"github.com/go-chi/chi/v5"
)

const apiPrefix = "/api/v2"

var pkgBase = cfg.Load().BasePath + "/pkg"

const cp = "/pkgp"

func vLitOne(w http.ResponseWriter, r *http.Request)   {}
func vRunTwo(w http.ResponseWriter, r *http.Request)   {}
func vParam(w http.ResponseWriter, r *http.Request)    {}
func vCond(w http.ResponseWriter, r *http.Request)     {}
func vStraight(w http.ResponseWriter, r *http.Request) {}
func vInline(w http.ResponseWriter, r *http.Request)   {}
func vLeaf(w http.ResponseWriter, r *http.Request)     {}
func vPkg(w http.ResponseWriter, r *http.Request)      {}
func vSeg(w http.ResponseWriter, r *http.Request)      {}
func vPathVar(w http.ResponseWriter, r *http.Request)  {}
func vOnly(w http.ResponseWriter, r *http.Request)     {}
func vMnt(w http.ResponseWriter, r *http.Request)      {}
func vExtra(w http.ResponseWriter, r *http.Request)    {}
func vCase(w http.ResponseWriter, r *http.Request)     {}
func vCase2(w http.ResponseWriter, r *http.Request)    {}
func vType(w http.ResponseWriter, r *http.Request)     {}
func vRecv(w http.ResponseWriter, r *http.Request)     {}
func vSel(w http.ResponseWriter, r *http.Request)      {}
func vPkgConst(w http.ResponseWriter, r *http.Request) {}

func mntRouter() http.Handler {
	r := chi.NewRouter()
	r.Get("/m", vMnt)
	return r
}

// The same name, bound from a literal here and from a runtime base below.
func registerLit(r chi.Router) {
	base := "/lita"
	r.Route(base, func(r chi.Router) {
		r.Get("/one", vLitOne)
	})
}

func registerRuntime(r chi.Router) {
	base := cfg.Load().BasePath + "/b"
	r.Route(base, func(r chi.Router) {
		r.Get("/two", vRunTwo)
	})
}

// A parameter is whatever the caller passes.
func registerParam(r chi.Router, base string) {
	r.Route(base, func(r chi.Router) {
		r.Get("/param", vParam)
	})
}

// Assigned in a branch: neither value is certain.
func registerCond(r chi.Router, admin bool) {
	cbase := "/c1"
	if admin {
		cbase = "/c2"
	}
	r.Route(cbase, func(r chi.Router) {
		r.Get("/cond", vCond)
	})
}

// A case clause is its own scope: its `cp` shadows the package const for
// the rest of that clause only, and each clause has its own.
func registerCases(r chi.Router, mode int, kind interface{}, ch chan string) {
	switch mode {
	case 1:
		cp := "/case"
		r.Get(cp+"/c", vCase)
	case 2:
		cp := "/case2"
		r.Route(cp, func(r chi.Router) {
			r.Get("/c2", vCase2)
		})
	}
	switch kind.(type) {
	case string:
		cp := "/typ"
		r.Get(cp+"/t", vType)
	}
	select {
	case cp := <-ch:
		r.Get(cp+"/recv", vRecv)
	default:
		cp := "/sel"
		r.Route(cp, func(r chi.Router) {
			r.Get("/s", vSel)
		})
	}
	r.Get(cp+"/pk", vPkgConst)
}

func registerVariants(r chi.Router) {
	registerCases(r, 1, "", nil)
	registerLit(r)
	registerRuntime(r)
	registerParam(r, cfg.Load().BasePath)
	registerCond(r, true)

	// Reassigned in straight-line code: the last value reaches the call.
	sbase := "/s1"
	sbase = sbase + "/s2"
	r.Route(sbase, func(r chi.Router) {
		r.Get("/straight", vStraight)
	})

	r.Route(cfg.Load().BasePath+"/inline", func(r chi.Router) {
		r.Get("/ping", vInline)
	})

	nbase := cfg.Load().BasePath + "/nest"
	r.Route(nbase, func(r chi.Router) {
		r.Route("/deep", func(r chi.Router) {
			r.Get("/leaf", vLeaf)
		})
	})

	r.Route(pkgBase, func(r chi.Router) {
		r.Get("/item", vPkg)
	})

	root := cfg.Load().BasePath
	r.Route(root+"/seg", func(r chi.Router) {
		r.Get("/x", vSeg)
	})

	p := cfg.Load().BasePath + "/pathvar"
	r.Get(p, vPathVar)

	only := cfg.Load().BasePath
	r.Route(only, func(r chi.Router) {
		r.Get("/only", vOnly)
	})

	mbase := cfg.Load().BasePath + "/mnt"
	r.Mount(mbase, mntRouter())

	r.Route(apiPrefix+"/extra", func(r chi.Router) {
		r.Get("/e", vExtra)
	})
}
