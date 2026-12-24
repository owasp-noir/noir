require "../../spec_helper"
require "../../../src/analyzer/engines/kotlin_constant_index"

private def index_kotlin_constants(index : Analyzer::Kotlin::ConstantIndex, base : String, source : String)
  index.add(base, source, Noir::TreeSitterKotlinRouteExtractor.extract_string_constants(source))
end

describe Analyzer::Kotlin::ConstantIndex do
  it "uses executable package declarations when indexing constants" do
    index = Analyzer::Kotlin::ConstantIndex.new
    constants = <<-KT
      /*
      package com.example.decoy
      */
      package com.example.actual
      const val API = "/actual"
      KT
    index_kotlin_constants(index, "base", constants)
    index.finalize

    route_source = "package com.example.actual\nfun route() = API"
    index.for_source("base", route_source, Hash(String, String).new)["API"].should eq("/actual")
  end

  it "does not import constants through a commented Kotlin import" do
    index = Analyzer::Kotlin::ConstantIndex.new
    constants = <<-KT
      package com.example.paths
      object Routes { const val ADMIN = "/admin" }
      KT
    index_kotlin_constants(index, "base", constants)
    index.finalize

    route_source = <<-KT
      package com.example.web
      /* outer
      /* nested */
      import com.example.paths.Routes.*
      */
      fun route() = ADMIN
      KT
    resolved = index.for_source("base", route_source, Hash(String, String).new)
    resolved.has_key?("ADMIN").should be_false
  end

  it "uses the live package instead of a commented package in route sources" do
    index = Analyzer::Kotlin::ConstantIndex.new
    index_kotlin_constants(index, "base", "package com.example.actual\nconst val API = \"/actual\"")
    index_kotlin_constants(index, "base", "package com.example.decoy\nconst val API = \"/decoy\"")
    index.finalize

    route_source = <<-KT
      /* package com.example.decoy */
      package com.example.actual
      fun route() = API
      KT
    index.for_source("base", route_source, Hash(String, String).new)["API"].should eq("/actual")
  end
end

describe "Kotlin constant import regressions" do
  it "does not pick the first conflicting wildcard import" do
    index = Analyzer::Kotlin::ConstantIndex.new
    index_kotlin_constants(index, "base", "package a\nconst val PATH = \"/a\"")
    index_kotlin_constants(index, "base", "package b\nconst val PATH = \"/b\"")
    index.finalize
    ["import a.*\nimport b.*", "import b.*\nimport a.*"].each do |imports|
      resolved = index.for_source("base", "package web\n#{imports}\nfun route() = PATH", Hash(String, String).new)
      resolved.has_key?("PATH").should be_false
    end
  end

  it "prefers explicit imports over same-package and wildcard constants" do
    index = Analyzer::Kotlin::ConstantIndex.new
    index_kotlin_constants(index, "base", "package web\nconst val PATH = \"/local\"")
    index_kotlin_constants(index, "base", "package shared\nconst val PATH = \"/shared\"")
    index_kotlin_constants(index, "base", "package extra\nconst val PATH = \"/extra\"")
    index.finalize
    resolved = index.for_source("base", "package web\nimport extra.*\nimport shared.PATH\nfun route() = PATH", Hash(String, String).new)
    resolved["PATH"]?.should eq("/shared")
    resolved = index.for_source("base", "package web\nimport extra.*\nfun route() = PATH", Hash(String, String).new)
    resolved["PATH"]?.should eq("/local")
  end

  it "does not pick a conflicting wildcard type-qualified constant" do
    index = Analyzer::Kotlin::ConstantIndex.new
    index_kotlin_constants(index, "base", "package a\nobject Paths { const val PATH = \"/a\" }")
    index_kotlin_constants(index, "base", "package b\nobject Paths { const val PATH = \"/b\" }")
    index.finalize
    resolved = index.for_source("base", "package web\nimport a.*\nimport b.*\nfun route() = Paths.PATH", Hash(String, String).new)
    resolved.has_key?("Paths.PATH").should be_false
  end

  it "keeps per-source constant tables independent when the project has no constants" do
    index = Analyzer::Kotlin::ConstantIndex.new
    index.finalize
    original = {"PATH" => "/local"}
    resolved = index.for_source("base", "fun route() = PATH", original)
    resolved["PATH"] = "/changed"
    original["PATH"].should eq("/local")
  end
end

describe "Kotlin qualified constant precedence" do
  it "prefers same-package type names over wildcard imports" do
    index = Analyzer::Kotlin::ConstantIndex.new
    index_kotlin_constants(index, "base", "package web\nobject Paths { const val PATH = \"/web\" }")
    index_kotlin_constants(index, "base", "package shared\nobject Paths { const val PATH = \"/shared\" }")
    index.finalize
    resolved = index.for_source("base", "package web\nimport shared.*\nfun route() = Paths.PATH", Hash(String, String).new)
    resolved["Paths.PATH"]?.should eq("/web")
  end
end
