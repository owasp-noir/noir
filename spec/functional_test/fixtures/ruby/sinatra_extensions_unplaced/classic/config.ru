require_relative "app"

map("/gem") { run GemApp }
map("/new") { run NewApp }
run GuideApp
