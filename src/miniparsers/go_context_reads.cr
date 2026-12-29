require "../models/endpoint"
require "../utils/go_string_literal"

# Request accessors on Gin and Echo contexts and their net/http requests.
# The adapters hand us one comment-stripped handler at a time. Scan it once
# even when several registrations or verbs share the same handler.
module Noir::GoContextReads
  GATE = /Query|Param|Form|Cookie|Header|PathValue|UserAgent|Referer|ContentType/

  # Consume unrelated Go literals before looking for a selector, including
  # raw strings that span lines. Only a whole literal key is evidence of a
  # read. A default value, a map write or a partial concatenation is not.
  READ = %r{
    (?:
      "(?:[^"\\\n]++|\\.)*+" | `[^`]*+` | '(?:[^'\\\n]++|\\.)*+'
      | \b(?:db|tx)\s*\.\s*Query\b | \b(?:resp|response)\s*\.\s*Header\b
    )(*SKIP)(*F)
    |
    \.\s*
    (?:
      (?<direct>Default(?:Query|PostForm)|(?:Get)?(?:Query|PostForm)(?:Array|Map)?|QueryParam|Param|GetHeader|FormFile|FormValue|PostFormValue|Cookie|PathValue)\s*\(
      |
      (?<collection>URL\s*\.\s*Query\s*\(\s*\)|QueryParams\s*\(\s*\)|Header|PostForm|Form)\s*
      (?:\.\s*(?<operation>Get|Has|Values)\s*\(|(?<index>\[))
    )
    \s*(?:"(?<key>(?:[^"\\\n]++|\\.)*+)"|`(?<raw>[^`]*+)`)\s*+
    (?(index)
      \](?!\s*(?:=(?!=)|(?:<<|>>|&\^|[-+*/%&|^])=))
      |
      (?:,?\s*\)|(?<more>,))
    )
  }x

  def self.apply(lines : Array(String), endpoints : Array(Endpoint), framework : Symbol, middleware = false)
    return if endpoints.empty? || lines.none?(&.matches?(GATE))
    text = lines.size == 1 ? lines.first : lines.join("\n")
    each_read(text, framework) do |name, kind|
      add(endpoints, framework, middleware, name, kind)
    end
  end

  def self.add(endpoints, framework, middleware, name, kind)
    endpoints.each do |ep|
      next if ep.method.empty? || ep.url.empty?
      next if kind == "path" && (framework == :echo || middleware) && !path_slot?(ep.url, name, framework)
      ep.push_param(Param.new(name, "", param_type(kind, ep.method)))
    end
  end

  def self.param_type(kind, method)
    return kind unless kind == "form_value"
    method.in?("POST", "PUT", "PATCH") ? "form" : "query"
  end

  # The line-oriented adapters share the same literal boundaries, decoding
  # and write exclusion. :http selects only the stdlib request accessors.
  def self.each_read(text : String, framework : Symbol, & : String, String ->)
    return unless text.matches?(GATE)
    seen = Set({String, String}).new
    text.scan(READ) do |match|
      kind = read_kind(match, framework) || next
      name = if key = match["key"]?
               Noir::GoStringLiteral.decode_content(key)
             else
               match["raw"].delete('\r')
             end
      next if name.empty? || !seen.add?({name, kind})
      yield name, kind
    end
  end

  private def self.read_kind(match, framework) : String?
    if direct = match["direct"]?
      # Query(path, handler) is also an HTTP registration.
      has_second_arg = !match["more"]?.nil?
      return unless direct.starts_with?("Default") == has_second_arg
      case direct
      when "Cookie"                    then "cookie"
      when "Param"                     then "path" unless framework == :http
      when "PathValue"                 then "path"
      when "FormValue"                 then "form_value"
      when "FormFile", "PostFormValue" then "form"
      when "QueryParam"                then "query" if framework == :echo
      when "GetHeader"                 then "header" if framework == :gin
      else
        return unless framework == :gin
        direct.includes?("Query") ? "query" : "form"
      end
    else
      return if match["more"]?
      collection = match["collection"]
      op = match["operation"]?
      return op == "Has" ? nil : "header" if collection == "Header"
      return if op == "Values"
      return "form_value" if collection == "Form"
      return "form" if collection == "PostForm"
      "query" if framework != :gin || collection.starts_with?("URL")
    end
  end

  private def self.path_slot?(url, name, framework)
    return url.ends_with?('*') if framework == :echo && name == "*"
    slot = ":#{name}"
    catch_all = "*#{name}" if framework == :gin
    url.split('/') do |segment|
      return true if segment.ends_with?(slot) || segment == catch_all
    end
    false
  end
end
