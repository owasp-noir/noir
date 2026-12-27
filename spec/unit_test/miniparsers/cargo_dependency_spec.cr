require "spec"
require "../../../src/miniparsers/cargo_dependency"

private MANIFEST = <<-TOML
  [package]
  name = "x"
  [dependencies]
  axum = "0.7"
  web = { package = "actix-web", version = "4" }
  [dev-dependencies]
  warp = "0.3"
  [workspace.dependencies]
  rocket = "0.5"
  [target.'cfg(unix)'.dependencies]
  tide = "0.16"
  TOML

describe Noir::CargoDependency do
  describe ".declares?" do
    it "finds a plain dependency" do
      Noir::CargoDependency.declares?(MANIFEST, "axum").should be_true
    end

    it "finds a renamed dependency by its package name" do
      Noir::CargoDependency.declares?(MANIFEST, "actix-web").should be_true
    end

    it "does not take the local name of a renamed dependency for the crate" do
      Noir::CargoDependency.declares?(MANIFEST, "web").should be_false
    end

    it "does not count dev-dependencies" do
      Noir::CargoDependency.declares?(MANIFEST, "warp").should be_false
    end

    it "counts workspace dependencies" do
      Noir::CargoDependency.declares?(MANIFEST, "rocket").should be_true
    end

    it "counts target specific dependencies" do
      Noir::CargoDependency.declares?(MANIFEST, "tide").should be_true
    end

    it "resolves renamed dependencies inherited from workspace dependencies" do
      workspace = <<-TOML
        [workspace.dependencies]
        web = { package = "actix-web", version = "4" }
        TOML
      package = <<-TOML
        [package]
        name = "server"
        [dependencies]
        web.workspace = true
        TOML

      Noir::CargoDependency.declares_package_dependency?(package, "actix-web", workspace).should be_true
      Noir::CargoDependency.declares_package_dependency?(package, "axum", workspace).should be_false
    end

    it "does not mistake an inherited alias for a second package" do
      workspace = %([workspace.dependencies]\naxum = { package = "actix-web", version = "4" })
      member = %([dependencies]\naxum.workspace = true)
      Noir::CargoDependency.declares_package_dependency?(member, "actix-web", workspace).should be_true
      Noir::CargoDependency.declares_package_dependency?(member, "axum", workspace).should be_false
      direct = %([dependencies]\naxum = "0.8")
      Noir::CargoDependency.declares_package_dependency?(direct, "axum", workspace).should be_true
    end

    it "resolves escaped workspace keys and ignores dev-only inheritance" do
      workspace = %([workspace.dependencies]\nweb = { package = "axum" })
      member = %([dependencies]\n"we\\u0062".workspace = true)
      Noir::CargoDependency.declares_package_dependency?(member, "axum", workspace).should be_true
      escaped = %([workspace.dependencies]\n"we\\u0062" = { package = "axum" })
      plain = %([dependencies]\nweb.workspace = true)
      Noir::CargoDependency.declares_package_dependency?(plain, "axum", escaped).should be_true
      dev = %([dev-dependencies]\nweb.workspace = true)
      Noir::CargoDependency.declares_package_dependency?(dev, "axum", workspace).should be_false
    end

    it "keeps a hex digit following a four-digit escape in an inherited key" do
      workspace = %([workspace.dependencies]\n"w\\u0065b" = { package = "axum" })
      member = %([dependencies]\n"w\\u0065b".workspace = true)
      Noir::CargoDependency.declares_package_dependency?(member, "axum", workspace).should be_true
      Noir::CargoDependency.declares_package_dependency?(member, "web", workspace).should be_false
      invalid = %([dependencies]\n"w\\u006" = "1")
      Noir::CargoDependency.declares_package_dependency?(invalid, "web").should be_false
    end

    it "resolves target-specific workspace dependency aliases" do
      workspace = <<-TOML
        [workspace.dependencies]
        http = { package = "actix-web", version = "4" }
        TOML
      package = <<-TOML
        [package]
        name = "server"
        [target.'cfg(unix)'.dependencies]
        http.workspace = true
        TOML

      Noir::CargoDependency.declares_package_dependency?(package, "actix-web", workspace).should be_true
    end

    it "does not find a crate that is not declared" do
      Noir::CargoDependency.declares?(MANIFEST, "nothing").should be_false
    end

    it "returns false for a manifest that does not parse" do
      Noir::CargoDependency.declares?("[[[ bar", "bar").should be_false
    end

    it "recovers a manifest with a mixed-type array" do
      manifest = "[dependencies]\nfoo = \"1\"\n[package.metadata]\nx = [1, \"a\"]\n"
      Noir::CargoDependency.declares?(manifest, "foo").should be_true
    end

    it "recovers a manifest with an empty inline table" do
      manifest = "[dependencies]\nbar = \"1\"\n[x]\ny = {}\n"
      Noir::CargoDependency.declares?(manifest, "bar").should be_true
    end
  end
end
