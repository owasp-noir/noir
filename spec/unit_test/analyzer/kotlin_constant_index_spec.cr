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
