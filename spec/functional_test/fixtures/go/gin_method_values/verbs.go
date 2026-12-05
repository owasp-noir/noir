package main

import "net/http"

var adminMethods = []string{"DELETE", http.MethodPatch}

const purgeMethod = http.MethodDelete

var sharedMethods = []string{http.MethodGet}
