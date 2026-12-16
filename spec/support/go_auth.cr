require "file_utils"
require "../spec_helper"
require "../../src/tagger/tagger"

# Write `fixture_lines` to a temp Go file, run GoAuthTagger against a single
# endpoint at `url`/`method` whose route is recorded at `line`, and return
# the (now possibly tagged) endpoint.
def run_go_auth(fixture_lines : Array(String), url : String, method : String, line : Int32, tech : String = "go_gin") : Endpoint
  CodeLocator.instance.clear_all
  tmpdir = File.tempname("go_rootgroup")
  Dir.mkdir_p(tmpdir)
  begin
    file = File.join(tmpdir, "main.go")
    File.write(file, fixture_lines.join("\n"))

    # The group-middleware pre-scan enumerates `.go` files via the file map,
    # so register the fixture there (mirrors the other GoAuthTagger specs).
    locator = CodeLocator.instance
    Dir.glob("#{tmpdir}/**/*").each do |f|
      next if File.directory?(f)
      locator.register_path(f)
    end

    noir_options = create_test_options
    noir_options["base"] = YAML::Any.new(tmpdir)
    details = Details.new(PathInfo.new(file, line))
    details.technology = tech
    endpoint = Endpoint.new(url, method, [] of Param, details)

    endpoints = [endpoint]
    GoAuthTagger.new(noir_options).perform(endpoints)
    endpoints.first
  ensure
    FileUtils.rm_rf(tmpdir)
  end
end
