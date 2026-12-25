require "spec"
require "../../../src/miniparsers/kotlin_route_extractor_ts"

describe "Kotlin constant declaration visibility" do
  it "skips calls with quoted arguments but keeps plain literals after comments or newlines" do
    calls = %(val page = req.query("page")\nval token = req.header("Authorization"))
    Noir::TreeSitterKotlinRouteExtractor.extract_string_constants(calls).should be_empty
    [" /* gap */ ", "\n", " // description\n"].each do |gap|
      source = %(#{calls}\nval PATH =#{gap}"/live")
      Noir::TreeSitterKotlinRouteExtractor.extract_string_constants(source)["PATH"]?.should eq("/live")
    end
  end

  it "keeps declarations in executable string templates" do
    source = <<-KT
      package com.example
      fun install() { println("${run { val API = "/template"; API }}") }
      KT

    constants = Noir::TreeSitterKotlinRouteExtractor.extract_string_constants(source)
    constants["API"]?.should eq("/template")
    constants.has_key?("com.example.API").should be_false
  end

  it "ignores declarations and type headers inside raw documentation strings" do
    source = <<-KT
      package com.example
      val guide = """
      object Phantom
      const val API = "/ghost"
      """
      const val API = "/live"
      KT

    constants = Noir::TreeSitterKotlinRouteExtractor.extract_string_constants(source)
    constants["API"]?.should eq("/live")
    constants["com.example.API"]?.should eq("/live")
    constants.keys.any?(&.starts_with?("Phantom.")).should be_false
  end

  it "keeps declarations aligned after multibyte raw literals on the same line" do
    source = <<-KT
      object Paths { val guide = """한글 const val GHOST = "/ghost" """; const val API = "/한글" + "/users" }
      KT

    constants = Noir::TreeSitterKotlinRouteExtractor.extract_string_constants(source)
    constants.has_key?("GHOST").should be_false
    constants["Paths.API"]?.should eq("/한글/users")
  end

  it "ignores parentheses inside constructor defaults when qualifying constants" do
    source = <<-KT
      package com.example
      class Paths(
          val label: String = "(",
      ) {
          companion object {
              const val API = "/live"
          }
      }
      KT

    constants = Noir::TreeSitterKotlinRouteExtractor.extract_string_constants(source)
    constants["Paths.API"]?.should eq("/live")
    constants["com.example.Paths.API"]?.should eq("/live")
    constants.has_key?("com.example.API").should be_false
  end

  it "keeps constants whose declaration tokens are separated by comments" do
    source = <<-KT
      object /* 설명 */ Paths {
          const /* declaration */ val API /* type */ : String = /* value */ "/한글" + "/users"
      }
      KT

    Noir::TreeSitterKotlinRouteExtractor.extract_string_constants(source)["Paths.API"]?.should eq("/한글/users")
  end
end
