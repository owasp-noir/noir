require_relative "app"

map("/api") { run MainApp }
run FrontApp
