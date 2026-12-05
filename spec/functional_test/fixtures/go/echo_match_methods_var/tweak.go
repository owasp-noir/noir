package main

import "net/http"

func init() {
	tweakedMethods[0] = http.MethodPut
}
