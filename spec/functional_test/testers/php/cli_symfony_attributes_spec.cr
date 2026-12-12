require "../../func_spec.cr"

build = ->(url : String, params : Array(Param)) do
  ep = Endpoint.new(url, "CLI", params)
  ep.protocol = "cli"
  ep
end

# Symfony command names: `#[AsCommand]` with a positional or a named name,
# over one line or several, `name:` after an `aliases:` array, `name|alias`
# and a hidden `|name`, and `$this->setName()` chained over two lines. An
# entity's `->setName()` in a command body names nothing. Each name is what
# symfony/console 6.4, 7.4 and 8.1 give the class. Console imports alone do
# not detect php_symfony, so the techs are php_cli and php_pure, which adds
# its per-file GET pseudo-endpoints.
endpoints = [
  build.call("cli://cli_symfony_attributes/app:backup", [Param.new("target", "", "argument")]),
  build.call("cli://cli_symfony_attributes/app:clean", [] of Param),
  build.call("cli://cli_symfony_attributes/app:import", [] of Param),
  build.call("cli://cli_symfony_attributes/app:secret", [] of Param),
  build.call("cli://cli_symfony_attributes/app:sync", [Param.new("dry-run", "", "flag")]),
  build.call("cli://cli_symfony_attributes/app:url", [Param.new("url", "", "argument")]),
  Endpoint.new("/src/BackupCommand.php", "GET"),
  Endpoint.new("/src/CleanCommand.php", "GET"),
  Endpoint.new("/src/ImportCommand.php", "GET"),
  Endpoint.new("/src/SecretCommand.php", "GET"),
  Endpoint.new("/src/SyncCommand.php", "GET"),
  Endpoint.new("/src/UrlCommand.php", "GET"),
]

tester = FunctionalTester.new("fixtures/php/cli_symfony_attributes/", {
  :techs     => 2,
  :endpoints => endpoints.size,
}, endpoints)
tester.perform_tests

it "names no command from an entity's setName or a bare root", tags: "functional" do
  urls = tester.app.endpoints.map(&.url)
  urls.should_not contain("cli://cli_symfony_attributes/not-a-command")
  urls.should_not contain("cli://cli_symfony_attributes")
end
