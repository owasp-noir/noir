package apiconst

import "net/http"

// Another package's slice: not read.
var WriteVerbs = []string{http.MethodPost}
