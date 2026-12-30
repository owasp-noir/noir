require_relative "app"

builder = Rack::Builder.new
builder.map("/built") { run BuiltApp }
self.map("/self") { run SelfApp }
run builder
