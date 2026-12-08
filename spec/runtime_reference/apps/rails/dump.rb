require "json"
ENV["RAILS_ENV"] = "production"
require_relative "src/config/application"

if ARGV == ["--version"]
  puts Rails.version
  exit
end

Rails.application.initialize!
rows = Rails.application.routes.routes.filter_map do |route|
  next unless route.defaults[:controller]&.start_with?("api/")

  path = route.path.spec.to_s.delete_suffix("(.:format)").gsub(/:(\w+)/, '{\1}')
  {method: route.verb, path: path}
end
puts JSON.generate(rows.uniq.sort_by { |row| [row[:path], row[:method]] })
