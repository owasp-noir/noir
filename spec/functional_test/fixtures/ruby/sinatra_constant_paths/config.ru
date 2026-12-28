require 'sinatra/base'
require 'sinatra/namespace'
Dir[File.join(__dir__, '{lib,stores,apps}', '*.rb')].each { |file| require file }

API_PREFIX = '/api/v2'
REPORTS = '/reports'

class ApiApp < Sinatra::Base
  register Sinatra::Namespace
  namespace API_PREFIX do
    get('/status') { 'ok' }
  end
end

class ReportsApp < Sinatra::Base
  get('/daily') { 'ok' }
end

map(REPORTS) { run ReportsApp }
map('/') { run ApiApp }

map(Paths::MAPPED) { map('/one') { run NestedMapApp } }
map "#{Paths::MAPPED}-two" do
  run InterpolatedMapApp
end
map('/table') { run Rack::URLMap.new(Paths::MAPPED => UrlMapApp, '/plain' => LiteralUrlMapApp) }
map(ENV.fetch('MAP_AT', '/envmap')) { run EnvMapApp }
# Also served at a path that is written out: that one is reported.
map(ENV.fetch('ALIAS_AT', '/alias')) { run AliasedApp }
map('/known') { run AliasedApp }
map(Paths::MAPPED + '-root') { run RootApp }
map('/') { run RootApp }
# Another class of the same last name is not under this prefix.
map(Paths::MAPPED + '-admin') { run Admin::Panel }
map('/') { run Public::Panel }
# The host of a full URL is not part of the path.
HOST = 'http://example.org/hosted'
map(HOST) { run HostedApp }
map('https://example.org/hosted-literal') { run HostedLiteralApp }
# One class has the name, and an include makes it visible here.
include Shop
map(Paths::MAPPED + '-shop') { run CartApp }
map('/shop-literal') { run LiteralCartApp }
# A gem's class, not the one in Local.
map(Paths::MAPPED + '-vendor') { run Vendor::Web }
