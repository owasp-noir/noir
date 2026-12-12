package main

import (
	"example.com/ginaccessorchain/sub"
	"github.com/gin-gonic/gin"
)

const BasePath = "/scim/v2"

func auth() gin.HandlerFunc { return func(c *gin.Context) { c.Next() } }

func newServer() *Server { return &Server{gin.New()} }

func h(c *gin.Context) {}

func main() {
	router := gin.New()
	eng = router
	sub.Eng = router
	pv = router.Group("/pv")
	srv := &Server{router}
	oth := &Other{router}
	srv.V1().POST("/login", h)
	srv.V2().GET("/a", h)
	srv.V5().GET("/i", h)
	srv.Admin().GET("/b", h)
	srv.V3().GET("/c", h)
	srv.V1().GET("/ping", h)
	oth.V1().GET("/ping", h)
	Api().GET("/e", h)
	sub.V9().GET("/f", h)
	Pv().GET("/g", h)
	srv.V1().Use(auth()).GET("/h", h)
	register(srv)
	newServer().V2().GET("/t", h)
	app := &App{router}
	app.V4().GET("/u", h)
	// Which V1 is not known here, nor the prefix Part's group carries.
	newServer().V1().GET("/q", h)
	part := &Part{pv}
	part.Items().GET("/r", h)
	srv.Re().GET("/w", h)
	srv.Re2().GET("/x", h)
	api = mk(router)
	Mv().GET("/y", h)
	fs := &FServer{Engine: router}
	fs.setup()
	fother := &FOther{Engine: router}
	fother.setup()
	fs.ApiX().GET("/2", h)
	hd := &Holder{}
	hd.api = router.Group("/api")
	hd.Api().GET("/3", h)
	router.Run()
}

func register(s *Server) { s.V1().GET("/s", h) }
