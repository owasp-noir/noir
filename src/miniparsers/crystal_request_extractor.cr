require "./crystal_lexer"

module Noir::CrystalRequestExtractor
  extend self

  record Access, name : String, kind : String

  READ = /(?<![\w.@:$])(\w+(?:\.\w+)*?)\s*(?:\[\s*|\.(?:fetch(?:_all)?|get(?:_raw)?|has_key\?)\s*\(\s*)(?::?"((?:[^"\\]++|\\.)+)"|'((?:[^'\\]++|\\.)+)'|:(\w+))(?=\s*(?:\]|\)|,))/

  # The adapter supplies its exact request accessors and parameter kinds.
  def each_access(source : String, accessors : Hash(String, String), & : String, String ->) : Nil
    return unless source.includes?('"') || source.includes?('\'') || source.includes?(':')
    cursor = nil.as(CrystalLexer::CodeCursor?)
    inspected = false
    source.scan(READ) do |match|
      offset = match.byte_begin(1)
      executable = if inspected
                     (cursor ||= CrystalLexer::CodeCursor.new(source)).code?(offset)
                   else
                     inspected = true
                     CrystalLexer.code_position?(source, offset)
                   end
      next unless executable
      next unless kind = accessors[match[1]]?
      name = match[2]? || match[3]? || match[4]
      next if name.includes?("\#{")
      name = name.gsub(/\\(["'\\])/, "\\1") if name.includes?('\\')
      yield name, kind
    end
  end

  def extract(source : String, accessors : Hash(String, String)) : Array(Access)
    result = [] of Access
    each_access(source, accessors) { |name, kind| result << Access.new(name, kind) }
    result
  end
end
