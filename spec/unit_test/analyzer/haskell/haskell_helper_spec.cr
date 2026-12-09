require "spec"
require "../../../../src/analyzer/analyzers/haskell/haskell_helper"

describe Analyzer::Haskell::Helper do
  describe ".strip_haskell_comments" do
    it "strips line comments and nested block comments while preserving newlines" do
      src = <<-HASKELL
        -- leading comment
        type API =
          {- outer {- inner -}
             still block -}
          "users" :> Get '[JSON] [User] -- trailing
        HASKELL

      cleaned = Analyzer::Haskell::Helper.strip_haskell_comments(src)
      cleaned.lines.size.should eq(src.lines.size)
      cleaned.should_not contain("leading comment")
      cleaned.should_not contain("outer")
      cleaned.should_not contain("trailing")
      cleaned.should contain(%("users" :> Get '[JSON] [User]))
    end

    it "does not toggle string mode on a double-quote char literal" do
      src = <<-HASKELL
        isQuote c = c == '"' -- real comment
        escaped c = c == '\\"' -- another comment
        type API = "items" :> Get '[JSON] [Item]
        HASKELL

      cleaned = Analyzer::Haskell::Helper.strip_haskell_comments(src)
      cleaned.should_not contain("real comment")
      cleaned.should_not contain("another comment")
      cleaned.should contain(%("items" :> Get '[JSON] [Item]))
    end

    it "preserves Haskell operators containing -- such as --> and <--" do
      src = <<-HASKELL
        rule = a --> b -- real comment
        rev  = x <-- y
        long = p ---> q
        HASKELL

      cleaned = Analyzer::Haskell::Helper.strip_haskell_comments(src)
      cleaned.should contain("a --> b")
      cleaned.should contain("x <-- y")
      cleaned.should contain("p ---> q")
      cleaned.should_not contain("real comment")
    end

    it "handles non-ASCII UTF-8 content without corrupting bytes" do
      src = "-- 한글 주석\ntype API = \"안녕\" :> Get '[JSON] Text {- 블록 -}\n"
      cleaned = Analyzer::Haskell::Helper.strip_haskell_comments(src)
      cleaned.should_not contain("한글")
      cleaned.should_not contain("블록")
      cleaned.should contain(%("안녕" :> Get '[JSON] Text))
    end
  end
end
