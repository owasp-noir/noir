package routes

import (
	"example.com/migrationfactory/handler"
	"example.com/migrationfactory/migrations/todoist"
	"example.com/migrationfactory/migrations/trello"
	"github.com/labstack/echo/v4"
)

func Setup(e *echo.Echo) {
	m := e.Group("/api/v1/migration")
	registerMigrations(m)
}

func registerMigrations(m *echo.Group) {
	todoistWeb := &handler.MigrationWeb{
		MigrationStruct: func() handler.Migrator { return &todoist.Migration{} },
	}
	todoistWeb.RegisterMigrator(m)

	trelloWeb := &handler.MigrationWeb{
		MigrationStruct: func() handler.Migrator { return &trello.Migration{} },
	}
	trelloWeb.RegisterMigrator(m)
}
