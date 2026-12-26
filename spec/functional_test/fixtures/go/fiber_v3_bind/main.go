package main

import f "github.com/gofiber/fiber/v3"

type Input struct {
	Title string `json:"title,omitempty" form:"form_title"`
	Skip  string `json:"-"`
}

func read(ctx f.Ctx, dst any) error {
	return ctx.Bind().Body(dst)
}

func create(ctx f.Ctx) error {
	var data Input
	return read(ctx, &data)
}

type Client struct{}

func (client Client) Bind() Client       { return client }
func (client Client) Body(dst any) error { return nil }

func main() {
	app := f.New()
	app.Post("/create", create)
	save := func(ctx f.Ctx) error {
		var data Input
		return ctx.Bind().
			JSON(&data)
	}
	app.Post("/json", save)
	app.Get("/books/:id", func(ctx f.Ctx) error {
		var filter struct {
			Term string `query:"q"`
		}
		var resource struct {
			ID    string `uri:"id"`
			Other string `uri:"other"`
		}
		_ = ctx.Bind().Query(&filter)
		return ctx.Bind().URI(&resource)
	})
	app.Post("/submit", func(ctx f.Ctx) error {
		var headers struct {
			Request string `header:"X-Request"`
		}
		var cookies struct {
			Session string `cookie:"session"`
		}
		_ = ctx.Bind().Header(&headers)
		_ = ctx.Bind().Cookie(&cookies)
		var data Input
		return ctx.Bind().Form(&data)
	})
	app.Get("/output", func(ctx f.Ctx) error {
		var fields struct {
			Name string `respHeader:"X-Output"`
		}
		var client Client
		var data Input
		_ = client.Bind().Body(&data)
		_ = ctx.Bind().RespHeader(&fields)
		return ctx.JSON("ctx.Bind().Body(&data)")
	})
}

func unrelated(ctx f.Ctx) error {
	return ctx.SendString(ctx.Query("unrelated"))
}
