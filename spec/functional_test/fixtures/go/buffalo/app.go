package actions

import b "github.com/gobuffalo/buffalo"

func App() *b.App {
    app := b.New(b.Options{})
    api := app.Group("/api")
    api.GET("/teams/{team_id}", show)
    api.Group("/v2").PATCH("/settings", update)
    api.Resource("/books", &BooksResource{})
    app.Redirect(301, "/old", "/api/books")
    return app
}
