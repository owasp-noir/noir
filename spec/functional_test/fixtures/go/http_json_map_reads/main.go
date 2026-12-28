package main

import (
	"encoding/json"
	"net/http"
)

func main() {
	http.HandleFunc("POST /entries", save)
	http.HandleFunc("PUT /entries", save)
	http.HandleFunc("POST /batch", batch)
}

func save(w http.ResponseWriter, r *http.Request) {
	var data map[string]any
	if err := json.NewDecoder(r.Body).Decode(&data); err != nil {
		return
	}
	const prefix = "entry_"
	if r.Method == http.MethodPut {
		_ = data[prefix+"id"]
	} else {
		_ = field(data, prefix+"name")
	}
	_, alias := data["tenant"], data
	alias["generated"] = alias["source"]
	if data := defaults(); data != nil {
		_ = data["internal"]
	}
}

func batch(w http.ResponseWriter, r *http.Request) {
	var rows []map[string]any
	json.NewDecoder(r.Body).Decode(&rows)
	if len(rows) != 0 {
		_ = rows[0]["first"]
	}
	for _, row := range rows {
		_ = field(row, "amount")
	}
}
