require "sinatra"
require_relative "app"

use AccountApp
use NamingApp
map("/pair") { run PairApp }
map("/left") { run LeftApp }
map("/right") { run RightApp }
map("/scoped") { run ScopedApp }
map("/chain") { run ChainApp }
map("/session") { run SessionApp }
map("/alpha") { run Alpha::App }
map("/beta") { run Beta::App }
map("/included") { run IncludedApp }
map("/nested") { run NestedApp }
map("/heir") { run HeirApp }
map("/unsure") { run UnsureApp }
map("/wrapped") { run WrappedApp.new }
run Sinatra::Application
