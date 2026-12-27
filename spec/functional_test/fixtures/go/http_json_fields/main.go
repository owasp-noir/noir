package main

import (
	"encoding/json"
	"net/http"
)

type Left struct {
	ID     int
	Cursor string `json:"\x63ursor"`
}

type Right struct {
	ID      bool
	Enabled bool `json:"enabled,string"`
}

type Input struct {
	Left
	Right
	Filter string "json:\"filter\""
	Skip   string `json:"-"`
}

type Override struct {
	Left
	ID    string
	Right `json:"options"`
}

func main() {
	http.HandleFunc("POST /search", func(w http.ResponseWriter, r *http.Request) {
		var input Input
		json.NewDecoder(r.Body).Decode(&input)
	})
	http.HandleFunc("PUT /replace", func(w http.ResponseWriter, r *http.Request) {
		var input Override
		json.NewDecoder(r.Body).Decode(&input)
	})
}
