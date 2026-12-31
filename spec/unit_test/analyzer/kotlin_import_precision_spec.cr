require "spec"
require "../../../src/analyzer/engines/kotlin_constant_index"
require "../../../src/miniparsers/kotlin_ktor_route_extractor_ts"

private def precision_constants(imports : String, reference = "PATH", package = "web", local = Hash(String, String).new)
  index = Analyzer::Kotlin::ConstantIndex.new
  index.add_qualified("base", {
    "first.PATH" => "/first", "second.PATH" => "/second", "web.PATH" => "/web",
    "first.Paths.PATH" => "/first/type", "second.Paths.PATH" => "/second/type", "web.Paths.PATH" => "/web/type",
  })
  index.add("base", "package web", {"web.PATH" => "/web", "web.Paths.PATH" => "/web/type"})
  index.finalize
  source = %(package #{package}\n#{imports}\nfun route() = #{reference})
  index.for_source("base", source, local)
end

describe "Kotlin constant import precision" do
  it "does not resolve conflicting explicit constants in either order" do
    ["import first.PATH\nimport second.PATH", "import second.PATH\nimport first.PATH"].each do |imports|
      precision_constants(imports).has_key?("PATH").should be_false
    end
  end

  it "accepts a repeated explicit import of the same constant" do
    precision_constants("import first.PATH\nimport first.PATH")["PATH"]?.should eq("/first")
  end

  it "blocks wildcard fallback for an unknown explicit constant" do
    precision_constants("import first.*\nimport missing.PATH").has_key?("PATH").should be_false
  end

  it "blocks same-package fallback for an unknown explicit constant" do
    precision_constants("import missing.PATH").has_key?("PATH").should be_false
  end

  it "blocks wildcard fallback for an unknown explicit type" do
    precision_constants("import first.*\nimport missing.Paths", "Paths.PATH", "other").has_key?("Paths.PATH").should be_false
  end

  it "blocks same-package fallback for an unknown explicit type" do
    precision_constants("import missing.Paths", "Paths.PATH").has_key?("Paths.PATH").should be_false
  end

  it "does not resolve conflicting explicit type imports" do
    precision_constants("import first.Paths\nimport second.Paths", "Paths.PATH").has_key?("Paths.PATH").should be_false
  end

  it "does not resolve conflicting aliases" do
    precision_constants("import first.PATH as ROUTE\nimport second.PATH as ROUTE", "ROUTE").has_key?("ROUTE").should be_false
  end

  it "keeps a source-local constant ahead of an imported constant" do
    precision_constants("import first.PATH", local: {"PATH" => "/local"})["PATH"]?.should eq("/local")
  end

  it "reads import path segments separated by block comments" do
    precision_constants("import first /* owner */ . PATH")["PATH"]?.should eq("/first")
  end

  it "reads whitespace around import navigation dots" do
    precision_constants("import first . Paths", "Paths.PATH")["Paths.PATH"]?.should eq("/first/type")
  end

  it "reads an import alias separated by comments" do
    precision_constants("import first.PATH /* alias */ as /* name */ ROUTE", "ROUTE")["ROUTE"]?.should eq("/first")
  end

  it "keeps an explicit alias ahead of wildcard candidates" do
    precision_constants("import second.*\nimport first.PATH as PATH")["PATH"]?.should eq("/first")
  end

  it "does not expose a renamed import under its original name" do
    precision_constants("import first.PATH as ROUTE", "PATH", "other").has_key?("PATH").should be_false
  end

  it "keeps source-relative type aliases out of the project table" do
    index = Analyzer::Kotlin::ConstantIndex.new
    source = %(package shared\nobject Paths { const val PATH = "/shared" })
    index.add("base", source, Noir::TreeSitterKotlinRouteExtractor.extract_string_constants(source))
    index.finalize
    index.constants_for("base").should eq({"shared.Paths.PATH" => "/shared"})
  end

  it "does not resolve an invisible type through the project fallback" do
    index = Analyzer::Kotlin::ConstantIndex.new
    model = %(package shared\nobject Paths { const val PATH = "/ghost" })
    index.add("base", model, Noir::TreeSitterKotlinRouteExtractor.extract_string_constants(model))
    index.finalize
    source = %(package web\nimport missing.Paths\nfun Route.api() { get(Paths.PATH) {} })
    local = index.for_source("base", source, Hash(String, String).new)
    Noir::TreeSitterKotlinKtorRouteExtractor.extract_file_routes(source, index.constants_for("base"), local_constants: local).routes.should be_empty
  end

  it "retains qualified constants declared in the default package" do
    index = Analyzer::Kotlin::ConstantIndex.new
    source = %(object Paths { const val PATH = "/default" })
    index.add("base", source, Noir::TreeSitterKotlinRouteExtractor.extract_string_constants(source))
    index.finalize
    index.constants_for("base")["Paths.PATH"]?.should eq("/default")
  end

  it "resolves a type-qualified constant from its own package" do
    precision_constants("", "Paths.PATH")["Paths.PATH"]?.should eq("/web/type")
  end
end
