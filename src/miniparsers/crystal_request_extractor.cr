require "./crystal_lexer"

module Noir::CrystalRequestExtractor
  extend self

  record Access, name : String, kind : String

  READ = /(?<![\w.@:$])(\w+(?:\.\w+)*?)\s*(?:\[\s*|\.(?:fetch(?:_all)?|get(?:_raw)?|has_key\?)\s*\(\s*)(?:"((?:[^"\\]++|\\.)+)"|'((?:[^'\\]++|\\.)+)'|:(\w+))(?=\s*(?:\]|\)|,))/

  # The adapter supplies its exact request accessors and parameter kinds.
  def extract(source : String, accessors : Hash(String, String)) : Array(Access)
    result = [] of Access
    return result unless source.includes?('"') || source.includes?('\'') || source.includes?(':')
    source.scan(READ) do |match|
      next unless kind = accessors[match[1]]?
      next unless CrystalLexer.code_position?(source, match.byte_begin(1))
      name = match[2]? || match[3]? || match[4]
      next if name.includes?("\#{")
      name = name.gsub(/\\(["'\\])/, "\\1") if name.includes?('\\')
      result << Access.new(name, kind)
    end
    result
  end
end
