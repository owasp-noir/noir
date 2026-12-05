package cfg

type Config struct{ BasePath string }

func Load() Config { return Config{BasePath: "/api"} }
