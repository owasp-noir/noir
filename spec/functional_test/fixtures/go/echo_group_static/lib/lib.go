package lib

import "github.com/labstack/echo/v5"

type Server struct {
	Echo *echo.Echo
}

func NewServer() *Server {
	return &Server{Echo: echo.New()}
}
