package main

import "net/http"

// Read from main.go: the package's only binding of the name.
var siblingMethods = []string{http.MethodPatch}

// Not read: another file of the package writes an element.
var tweakedMethods = []string{http.MethodGet}
