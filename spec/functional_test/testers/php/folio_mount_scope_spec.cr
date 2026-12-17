require "../../func_spec.cr"

describe "Folio mount scope", tags: "functional" do
  before_each do
    CodeLocator.instance.clear_all
  end

  it "uses the default pages mount in projects without explicit mounts" do
    dir = File.tempname("noir_folio_mounts")
    files = {
      "explicit/composer.json"                          => %({"require":{"laravel/folio":"^1.1"}}),
      "explicit/app/Providers/FolioServiceProvider.php" => "<?php Folio::path(resource_path('views/custom'))->uri('/explicit');",
      "explicit/resources/views/custom/index.blade.php" => "<h1>Explicit</h1>",
      "explicit/resources/views/pages/stray.blade.php"  => "<h1>Not mounted</h1>",
      "implicit/composer.json"                          => %({"require":{"laravel/folio":"^1.1"}}),
      "implicit/resources/views/pages/index.blade.php"  => "<h1>Home</h1>",
      "implicit/resources/views/pages/about.blade.php"  => "<h1>About</h1>",
    }
    files.each do |name, body|
      path = File.join(dir, name)
      Dir.mkdir_p(File.dirname(path))
      File.write(path, body)
    end

    options = ConfigInitializer.new.default_options
    options["base"] = YAML::Any.new([YAML::Any.new(dir)])
    options["nolog"] = YAML::Any.new(true)
    runner = NoirRunner.new(options)
    runner.detect
    runner.analyze
    routes = runner.endpoints.map { |endpoint| "#{endpoint.method} #{endpoint.url}" }

    routes.includes?("GET /explicit").should be_true
    routes.includes?("GET /").should be_true
    routes.includes?("GET /about").should be_true
    routes.includes?("GET /stray").should be_false
  ensure
    FileUtils.rm_rf(dir) if dir
  end
end
