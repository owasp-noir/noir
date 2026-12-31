# Value comparison for go_static_paths_reference.py. Unread values stay conservative.
require "json"
require "../src/miniparsers/go_route_extractor_ts"

cases = JSON.parse(File.read(ARGV[0])).as_a
folded = mismatches = 0
cases.each do |item|
  expr = item["expression"].as_s
  source = "package app\nvar result = #{expr}\n"
  if got = Noir::TreeSitterGoRouteExtractor.extract_string_values(source)["result"]?
    folded += 1
    unless got == item["expected"].as_s
      mismatches += 1
      puts({expression: expr, expected: item["expected"].as_s, actual: got}.to_json)
    end
  end
end
puts({cases: cases.size, folded: folded, unread: cases.size - folded, mismatches: mismatches}.to_json)
exit(mismatches == 0 ? 0 : 1)
