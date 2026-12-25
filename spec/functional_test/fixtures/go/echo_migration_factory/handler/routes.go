package handler

import "github.com/labstack/echo/v4"

type Migrator interface {
	Name() string
}

type MigrationWeb struct {
	MigrationStruct func() Migrator
}

func (mw *MigrationWeb) RegisterMigrator(g *echo.Group) {
	ms := mw.MigrationStruct()
	g.GET("/"+ms.Name()+"/auth", mw.Auth)
	g.GET("/"+ms.Name()+"/status", mw.Status)
	g.POST("/"+ms.Name()+"/migrate", mw.Migrate)
}

func (mw *MigrationWeb) Auth(c echo.Context) error    { return nil }
func (mw *MigrationWeb) Status(c echo.Context) error  { return nil }
func (mw *MigrationWeb) Migrate(c echo.Context) error { return nil }
