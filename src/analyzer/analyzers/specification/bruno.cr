require "../../engines/specification_engine"

module Analyzer::Specification
  class Bruno < SpecificationEngine
    analyzer_for "bruno"

    HTTP_METHODS = {"get", "post", "put", "patch", "delete", "head", "options"}

    def analyze
      each_spec_file(Noir::LocatorKeys::BRUNO_BRU) do |bruno_file|
        content = read_file_content(bruno_file)
        details = Details.new(PathInfo.new(bruno_file))
        process_bru(content, details)
      end

      @result
    end

    private record Block, name : String, body : String

    # The `.bru` format is `name { body }` blocks with no nesting beyond
    # body content. We walk char-by-char and brace-count so that
    # `body:json { { "a": 1 } }` (where the body itself is JSON) works.
    # A brace inside a JSON string has no effect on the block's depth.
    private def parse_blocks(content : String) : Array(Block)
      blocks = [] of Block
      chars = content.chars
      size = chars.size
      i = 0
      while i < size
        while i < size && chars[i].whitespace?
          i += 1
        end
        break if i >= size

        name_start = i
        while i < size && chars[i] != '{' && chars[i] != '\n'
          i += 1
        end

        if i >= size || chars[i] != '{'
          # Not a block header on this line; skip to newline and retry.
          while i < size && chars[i] != '\n'
            i += 1
          end
          next
        end

        name = chars[name_start...i].join.strip
        i += 1 # consume '{'

        depth = 1
        body_start = i
        json_body = name.downcase == "body:json"
        in_string = false
        escaped = false
        while i < size && depth > 0
          char = chars[i]
          if in_string
            if escaped
              escaped = false
            elsif char == '\\'
              escaped = true
            elsif char == '"'
              in_string = false
            end
          elsif json_body && char == '"'
            in_string = true
          elsif char == '{'
            depth += 1
          elsif char == '}'
            depth -= 1
          end
          i += 1
        end

        body_end = depth == 0 ? i - 1 : i
        body = chars[body_start...body_end].join
        blocks << Block.new(name, body) unless name.empty?
      end
      blocks
    end

    private def parse_kv_lines(body : String) : Array(Tuple(String, String))
      pairs = [] of Tuple(String, String)
      body.each_line do |line|
        stripped = line.strip
        next if stripped.empty?
        next if stripped.starts_with?('~') # disabled entry
        idx = stripped.index(':')
        next if idx.nil?
        key = stripped[0...idx].strip
        value = stripped[(idx + 1)..].strip
        next if key.empty?
        pairs << {key, value}
      end
      pairs
    end

    private def process_bru(content : String, details)
      blocks = parse_blocks(content)

      method = nil
      url = nil
      params = [] of Param

      blocks.each do |block|
        name = block.name.downcase
        case name
        when "meta"
          # Metadata only; no endpoint signal.
        when "get", "post", "put", "patch", "delete", "head", "options"
          method = name.upcase
          parse_kv_lines(block.body).each do |k, v|
            url = v if k.downcase == "url"
          end
        when "query", "params:query"
          parse_kv_lines(block.body).each do |k, v|
            params << Param.new(k, v, "query")
          end
        when "params:path"
          parse_kv_lines(block.body).each do |k, v|
            params << Param.new(k, v, "path")
          end
        when "headers"
          parse_kv_lines(block.body).each do |k, v|
            next if k.downcase == "content-type"
            params << Param.new(k, v, "header")
          end
        when "body:json"
          json_body_pairs(block.body, MUSTACHE_VAR).each { |k, v| params << Param.new(k, v, "json") }
        when "body:form-urlencoded"
          parse_kv_lines(block.body).each do |k, v|
            params << Param.new(k, v, "form")
          end
        when "body:multipart-form"
          parse_kv_lines(block.body).each do |k, v|
            params << Param.new(k, v, "form")
          end
        end
      end

      resolved_method = method
      resolved_url = url
      return if resolved_method.nil? || resolved_url.nil?

      url_path = template_url_path(resolved_url, MUSTACHE_VAR)
      return if url_path.empty?

      @result << Endpoint.new(url_path, resolved_method, params, details)
    rescue e
      @logger.debug "Exception processing .bru block"
      @logger.debug_sub e
    end
  end
end
