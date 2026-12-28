package main

func field(values map[string]any, key string) any {
	return values[key]
}

func defaults() map[string]any {
	return map[string]any{"internal": true}
}
