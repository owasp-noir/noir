package main

import "github.com/gin-gonic/gin"

// Two types each holding a group in a field named `api`.
type FServer struct {
	*gin.Engine
	api *gin.RouterGroup
}

type FOther struct {
	*gin.Engine
	api *gin.RouterGroup
}

func (s *FServer) setup() { s.api = s.Group("/sapi") }

func (s *FOther) setup() { s.api = s.Group("/oapi") }

// Served under /sapi/x; the group map's `s.api` may be FOther's.
func (s *FServer) ApiX() *gin.RouterGroup { return s.api.Group("/x") }

// A group field set from main through another variable name.
type Holder struct{ api *gin.RouterGroup }

func (s *Holder) Api() *gin.RouterGroup { return s.api }
