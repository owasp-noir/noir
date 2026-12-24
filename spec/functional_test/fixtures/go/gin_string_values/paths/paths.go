package paths

const A, B = "/export-a", "/export-b"

const (
	Root = "/repeated"
	Repeated
)

func unrelated() { Root := "/local"; _ = Root }
