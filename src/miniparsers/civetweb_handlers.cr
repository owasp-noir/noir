require "./c_http_support"

module Noir
  # Resolve the C++ object passed to CivetServer.addHandler. Index variable
  # declarations once per file instead of searching the file for every class
  # at every mount. Only keep declarations of classes with a local body.
  class CivetwebHandlers
    alias Body = Tuple(String, Int32)
    @classes = {} of String => Body
    @variables = {} of String => Array(Tuple(Int32, String))

    CLASS_DECL = /\b(?:class|struct)\s+([A-Za-z_]\w*)\b[^;{]*\{/
    VARIABLE   = /\b([A-Za-z_]\w*)[\s*&>]+([A-Za-z_]\w*)\s*(?=[;=({])/
    FACTORY    = /\bmake_(?:unique|shared)\s*<\s*([A-Za-z_]\w*)\s*>/
    AUTO_DECL  = /\bauto[\s*&]+([A-Za-z_]\w*)\s*=\s*(?:new\s+([A-Za-z_]\w*)|(?:std::)?#{FACTORY})/
    DIRECT     = /\A(?:new\s+([A-Za-z_]\w*)|([A-Za-z_]\w*)\s*[{(])/

    DECLARATION = Regex.union(AUTO_DECL, VARIABLE)

    def initialize(unit : CHttpSupport::Unit)
      source = unit.source
      CHttpSupport.each_code_match(source, CLASS_DECL) do |m|
        open = m.byte_end(0) - 1
        close = CppCalleeExtractor.find_matching_delimiter(source, open, '{', '}') || next
        @classes[m[1]] ||= {source.byte_slice(open + 1, close - open - 1), CHttpSupport.line_of(unit, open)}
      end
      return if @classes.empty?

      CHttpSupport.each_code_match(source, DECLARATION) do |m|
        name, type = m[1]? ? {m[1], m[2]? || m[3]} : {m[5], m[4]}
        next unless @classes.has_key?(type)
        (@variables[name] ||= [] of Tuple(Int32, String)) << {m.byte_begin(0), type}
      end
    end

    def body(handler : String, at : Int32) : Body?
      clean = handler.strip.lchop('&').lchop('*').strip.rchop(".get()").strip
      if direct = clean.match(DIRECT)
        return @classes[direct[1]? || direct[2]]?
      end
      if factory = clean.match(FACTORY)
        return @classes[factory[1]]?
      end
      declarations = @variables[clean]? || return
      index = declarations.bsearch_index { |entry| entry[0] >= at } || declarations.size
      @classes[declarations[index - 1][1]]? if index > 0
    end
  end
end
