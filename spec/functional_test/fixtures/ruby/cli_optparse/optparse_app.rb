require "optparse"

options = {}
OptionParser.new do |opts|
  opts.banner = "Usage: optparser [options]"
  opts.on("-v", "--verbose", "Run verbosely") { options[:verbose] = true }
  opts.on("-p", "--port PORT", Integer, "Port to bind") { |p| options[:port] = p }
end.parse!

hint = "ARGV[99] ENV['FAKE'] ENV.fetch('HIDDEN') < ApplicationController"
option_hint = "opts.on('--fake', 'documented example')"
commander_hint = "c.option '--also-fake', 'example'"
program_hint = "program :name, 'quoted'"
banner_hint = 'banner = "Usage: quoted"'
db = ENV["DATABASE_URL"]
puts db
