require "../../func_spec.cr"

# The Laravel analyzer decides some routes from files it only checks for or
# reads: the `channels:` file `withRouting` names, and config/filesystems.php
# for storage routes. An `--exclude-path` file is not part of the scan, so it
# must not count as present.
empty_count = Hash(Symbol, Int32).new
no_endpoints = [] of Endpoint

def laravel_excluding(fixture : String, pattern : String) : FunctionalTester
  overrides = Hash(String, YAML::Any).new
  overrides["exclude_path"] = YAML::Any.new(pattern)
  FunctionalTester.new(fixture, Hash(Symbol, Int32).new, [] of Endpoint, overrides)
end

channels = FunctionalTester.new("fixtures/php/laravel_routing_channels/", empty_count, no_endpoints)
channels_excluded = laravel_excluding("fixtures/php/laravel_routing_channels/", "channels.php")
storage = FunctionalTester.new("fixtures/php/laravel_storage_routes/", empty_count, no_endpoints)
storage_excluded = laravel_excluding("fixtures/php/laravel_storage_routes/", "filesystems.php")

describe "Laravel routes decided by files under --exclude-path", tags: "functional" do
  it "registers broadcasting auth for a channels file in the scan" do
    channels.endpoints.map(&.url).should contain("/broadcasting/auth")
  end

  it "registers none when the channels file is excluded" do
    urls = channels_excluded.endpoints.map(&.url)
    urls.should_not contain("/broadcasting/auth")
    urls.should contain("/listed")
  end

  it "serves the disks config/filesystems.php declares" do
    storage.endpoints.map(&.url).should contain("/files/{path:.*}")
  end

  it "ignores an excluded config/filesystems.php" do
    urls = storage_excluded.endpoints.map(&.url)
    urls.should_not contain("/files/{path:.*}")
    urls.should contain("/v11_23")
  end
end
