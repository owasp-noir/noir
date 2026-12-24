require "spec"
require "../../../src/analyzer/analyzers/haskell/haskell_helper"

describe Noir::HaskellSourceIndex do
  it "stops an application before the next layout sibling" do
    syntax = Analyzer::Haskell::Helper.source_index(<<-HS)
      main = scotty 3000 $ do
        get
          -- comment
          "/one" $ text "one"
        get "/two" $ text "two"
      HS
    syntax.ends[1].should eq 4
    line, last = syntax.literal_head(1)
    line.should contain("\"/one\"")
    last.should eq 3
  end

  it "indexes quasiquotes by source row and ignores strings that resemble them" do
    syntax = Analyzer::Haskell::Helper.source_index(<<-HS)
      doc = "한글 [parseRoutes| /fake |]"
      routes = [parseRoutes|
      / HomeR GET
      |]
      HS
    found = [] of Tuple(String, String, Int32)
    syntax.each_quasiquote { |name, body, row| found << {name, body.strip, row} }
    found.should eq [{"parseRoutes", "/ HomeR GET", 2}]
  end

  it "hides quoted examples from application and layout scans while retaining the original spans" do
    syntax = Analyzer::Haskell::Helper.source_index(<<-HS)
      main = scotty 3000 $ do
        get "/real" $ do
          let doc = [r|
      get "/ghost" $ text "예시"
      |]
          text doc
        get "/next" $ text "ok"
      HS
    syntax.ends[1].should eq 6
    syntax.text.should_not contain("/ghost")
    syntax.lines[6].should contain("/next")
    syntax.each_quasiquote { |_, body, _| body.should contain("/ghost") }
  end

  it "counts record delimiters outside type literals" do
    syntax = Analyzer::Haskell::Helper.source_index("data Routes a = Routes\n  { field :: a :- \"}\" :> Get\n  }")
    syntax.record_body(0).try(&.[0].strip).should eq "field :: a :- \"}\" :> Get"
  end
end
