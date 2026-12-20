package main

const documentation = "net/http"

type fakeHTTP struct{}

func (fakeHTTP) HandleFunc(string, any) {}

func configure(http fakeHTTP) {
	http.HandleFunc("/not-an-endpoint", nil)
}
