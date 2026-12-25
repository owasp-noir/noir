require "../../../miniparsers/haskell_source_index"
require "../../../models/analyzer"

module Analyzer::Haskell
  # Shared helpers for the Haskell framework analyzers (Scotty, Servant).
  module Helper
    extend self

    def source_index(content : String) : Noir::HaskellSourceIndex
      Noir::HaskellSourceIndex.new(content)
    end

    # Blank out `--` line comments and nested `{- -}` block comments while
    # PRESERVING newlines/offsets, so a multi-line comment doesn't collapse
    # lines and shift every later endpoint's reported line number.
    def strip_haskell_comments(text : String) : String
      return text unless text.includes?("--") || text.includes?("{-")

      Noir::HaskellCalleeExtractor.source_views(text)[1]
    end
  end
end
