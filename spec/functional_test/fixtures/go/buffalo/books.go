package actions

import "github.com/gobuffalo/buffalo"

type BooksResource struct{ buffalo.BaseResource }

func (r BooksResource) ParamKey() string { return "isbn" }
func (r BooksResource) New(c buffalo.Context) error { return nil }
func (r BooksResource) Edit(c buffalo.Context) error { return nil }
