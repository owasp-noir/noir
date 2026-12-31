require "spec"
require "../../../src/analyzer/engines/kotlin_constant_index"
require "../../../src/miniparsers/kotlin_ktor_route_extractor_ts"

private def linked_index(sources : Array(String))
  index = Analyzer::Kotlin::ConstantIndex.new
  sources.each do |source|
    index.add("base", source, Noir::TreeSitterKotlinRouteExtractor.extract_string_constants(source))
  end
  index.finalize
  index
end

private def linked_paths(sources : Array(String), imports = "import routes.Routes", expression = "Routes.ITEM")
  index = linked_index(sources)
  source = %(package web\n#{imports}\nfun Route.api() { get(#{expression}) {} })
  local = index.for_source("base", source, Hash(String, String).new)
  Noir::TreeSitterKotlinKtorRouteExtractor.extract_file_routes(source, index.constants_for("base"), local_constants: local).routes.map(&.path)
end

describe "Kotlin linked constant scopes" do
  it "resolves templates through another object in the declaring package" do
    sources = [
      %(package paths\nobject Paths { const val ROOT = "/api" }),
      %(package paths\nobject Routes { const val ITEM = "${Paths.ROOT}/items" }),
    ]
    linked_paths(sources, "import paths.Routes").should eq(["/api/items"])
  end

  it "resolves a template through its declaring file's explicit type import" do
    sources = [
      %(package paths\nobject Paths { const val ROOT = "/api" }),
      %(package routes\nimport paths.Paths\nobject Routes { const val ITEM = "${Paths.ROOT}/items" }),
    ]
    linked_paths(sources).should eq(["/api/items"])
  end

  it "resolves a template through its declaring file's type alias" do
    sources = [
      %(package paths\nobject Paths { const val ROOT = "/api" }),
      %(package routes\nimport paths.Paths as P\nobject Routes { const val ITEM = "${P.ROOT}/items" }),
    ]
    linked_paths(sources).should eq(["/api/items"])
  end

  it "resolves a template through a bare constant import" do
    sources = [
      %(package paths\nconst val ROOT = "/api"),
      %(package routes\nimport paths.ROOT\nconst val ITEM = "$ROOT/items"),
    ]
    linked_paths(sources, "import routes.ITEM", "ITEM").should eq(["/api/items"])
  end

  it "resolves a reverse-ordered chain across three declaring files" do
    sources = [
      %(package routes\nimport middle.Base\nobject Routes { const val ITEM = "${Base.PATH}/items" }),
      %(package middle\nimport paths.Paths\nobject Base { const val PATH = "${Paths.ROOT}/v2" }),
      %(package paths\nobject Paths { const val ROOT = "/api" }),
    ]
    linked_paths(sources).should eq(["/api/v2/items"])
  end

  it "does not replace a missing explicit owner with a visible package constant" do
    sources = [
      %(package routes\nobject Paths { const val ROOT = "/ghost" }),
      %(package routes\nimport missing.Paths\nobject Routes { const val ITEM = "${Paths.ROOT}/items" }),
    ]
    linked_paths(sources).should_not contain("/ghost/items")
  end

  it "does not choose a conflicting wildcard owner for a constant initializer" do
    sources = [
      %(package one\nobject Paths { const val ROOT = "/one" }),
      %(package two\nobject Paths { const val ROOT = "/two" }),
      %(package routes\nimport one.*\nimport two.*\nobject Routes { const val ITEM = "${Paths.ROOT}/items" }),
    ]
    paths = linked_paths(sources)
    paths.should_not contain("/one/items")
    paths.should_not contain("/two/items")
  end

  it "preserves escaped dollar signs while linking declarations" do
    sources = [
      %(package paths\nobject Paths { const val ROOT = "/api" }),
      "package routes\nimport paths.Paths\nobject Routes { const val ITEM = \"/\\${Paths.ROOT}/items\" }",
    ]
    index = linked_index(sources)
    Noir::KotlinStringLiteral.render(index.constants_for("base")["routes.Routes.ITEM"]).should eq(%q(/${Paths.ROOT}/items))
  end

  it "links concatenated references in the declaring package" do
    sources = [
      %(package paths\nobject Paths { const val ROOT = "/api" }),
      %(package paths\nobject Routes { const val ITEM = Paths.ROOT + "/items" }),
    ]
    linked_paths(sources, "import paths.Routes").should eq(["/api/items"])
  end

  it "keeps an initializer's local constant ahead of an import" do
    sources = [
      %(package paths\nconst val ROOT = "/external"),
      %(package routes\nimport paths.ROOT\nconst val ROOT = "/local"\nobject Routes { const val ITEM = "$ROOT/items" }),
    ]
    linked_paths(sources).should eq(["/local/items"])
  end

  it "bounds cyclic initializer expansion" do
    index = linked_index([%(package routes\nobject Routes { const val ITEM = "loop-$ITEM" })])
    index.constants_for("base").each_value { |value| value.bytesize.should be <= Noir::TreeSitterKotlinRouteExtractor::MAX_EXPANDED_CONSTANT_SIZE }
  end

  it "keeps linked values stable when finalized again" do
    sources = [
      %(package paths\nobject Paths { const val ROOT = "/api" }),
      %(package routes\nimport paths.Paths as P\nobject Routes { const val ITEM = "${P.ROOT}/items" }),
    ]
    index = linked_index(sources)
    before = index.constants_for("base").dup
    index.finalize
    index.constants_for("base").should eq(before)
    before["routes.Routes.ITEM"]?.should eq("/api/items")
  end
end
