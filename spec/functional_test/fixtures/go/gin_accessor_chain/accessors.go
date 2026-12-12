package main

import "github.com/gin-gonic/gin"

type Server struct{ *gin.Engine }

type Other struct{ *gin.Engine }

type App struct{ engine *gin.Engine }

// Embeds a group whose own prefix is set by whoever builds it.
type Part struct{ *gin.RouterGroup }

var eng *gin.Engine
var pv *gin.RouterGroup

func (s *Server) V1() *gin.RouterGroup { return s.Group("/sv1") }

func (s *Server) V2() *gin.RouterGroup {
	g := s.Group("/sv2")
	return g
}

func (s *Server) V5() *gin.RouterGroup {
	g := s.Group("/sv5")
	return g
}

func (s *Server) Admin() *gin.RouterGroup { return s.V1().Group("/adm") }

func (s *Server) V3() *gin.RouterGroup { return s.Group(BasePath+"/v3", auth()) }

func (o *Other) V1() *gin.RouterGroup { return o.Group("/other1") }

func (a *App) V4() *gin.RouterGroup { return a.engine.Group("/v4") }

func (p *Part) Items() *gin.RouterGroup { return p.Group("/items") }

func Api() *gin.RouterGroup { return eng.Group("/papi") }

func Pv() *gin.RouterGroup { return pv }

// `g` reassigned before it is returned: either prefix may be served.
func (s *Server) Re() *gin.RouterGroup {
	g := s.Group("/ra")
	if s.Engine != nil {
		g = s.Group("/rb")
	}
	return g
}

func (s *Server) Re2() *gin.RouterGroup {
	var g *gin.RouterGroup
	g = s.Group("/rc")
	return g
}

// A group variable whose prefix a helper call sets.
var api *gin.RouterGroup

func mk(r *gin.Engine) *gin.RouterGroup { return r.Group("/mk") }

func Mv() *gin.RouterGroup { return api.Group("/mv") }
