require "../utils/call_fold"
require "../utils/jvm_delimiter"
require "../utils/line_comment"
require "../utils/top_level_split"

module Noir::ElixirPlugJsonBody
  BODY_ASSIGN = /\A\{\s*:ok\s*,\s*([a-z_]\w*)\s*,\s*[a-z_]\w*\s*\}\s*=(?![=>~])\s*(.*)\z/
  BODY_READ   = /\A(?:Plug\.Conn\.)?read_body\s*(\()\s*conn\s*(?=[,)])/
  ASSIGN      = /\A([a-z_]\w*)\s*=(?![=>~])\s*(.*)\z/
  DECODE      = /\AJason\.decode!\s*\(\s*([a-z_]\w*)\s*\)\z/
  BRANCH      = /\A(?:else|rescue|catch|after)\b|->\s*\z/

  # Scan quoted literals as alternatives so identifiers inside them never
  # start a key read. JSON object keys are Elixir strings, not charlists.
  KEY_READ = /
    (?<![\w.:@])([a-z_]\w*)\s*\[\s*"([^"\\]+)"\s*\]
    | (?<![\w.])Map\.(?:get|fetch!?)\s*\(\s*([a-z_]\w*)\s*,\s*"([^"\\]+)"\s*(?=[,)])
    | "(?:\\.|[^"\\])*" | '(?:\\.|[^'\\])*'
  /x

  SIGIL_OR_STRING = /~[A-Za-z]+([([{<|\/])|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'/
  SIGIL_CLOSERS   = {'(' => ')', '[' => ']', '{' => '}', '<' => '>'}
  STATEMENTS      = Noir::TopLevelSplit::Rules.new

  # Follow local bindings from Plug.Conn.read_body to Jason.decode! within
  # one route. The caller supplies the Elixir block depth calculation.
  def self.keys(lines : Array(String), &block_depth_delta : String -> Int32) : Set(String)
    keys = Set(String).new
    return keys unless lines.any?(&.includes?("read_body")) && lines.any?(&.includes?("Jason.decode!"))

    scopes = [{} of String => Symbol]
    fold_body(lines).each do |line|
      code = mask_sigils(line).strip
      next if code.empty?

      depth_delta = yield code
      if depth_delta == 0 && scopes.size > 1 && code.matches?(BRANCH)
        scopes[-1] = scopes[-2].dup
      end

      statements = code.includes?(';') ? Noir::TopLevelSplit.split(code, ';', STATEMENTS) : [code]
      bindings = scopes.last
      statements.each do |statement|
        collect_keys(keys, statement, bindings)
        update_bindings(statement, bindings)
      end

      depth_delta.times { scopes << scopes.last.dup }
      (-depth_delta).times { scopes.pop if scopes.size > 1 }
    end
    keys
  end

  private def self.fold_body(lines : Array(String)) : Array(String)
    heredoc = nil
    Noir::CallFold.fold(lines, keep_continuations: false) do |line|
      code = Noir::LineComment.strip(line, '#').rstrip
      if delimiter = heredoc
        heredoc = nil if code.lstrip.starts_with?(delimiter)
        ""
      else
        heredoc = code[-3, 3] if code.ends_with?("\"\"\"") || code.ends_with?("'''")
        code
      end
    end
  end

  private def self.collect_keys(keys : Set(String), statement : String, bindings : Hash(String, Symbol)) : Nil
    return unless bindings.has_value?(:json)

    statement.scan(KEY_READ) do |read|
      local = read[1]? || read[3]?
      next unless local && bindings[local]? == :json
      key = read[2]? || read[4]?
      keys << key if key
    end
  end

  # Hide sigil contents before splitting statements or looking for reads.
  # A semicolon inside a sigil is literal text, even without paired delimiters.
  private def self.mask_sigils(line : String) : String
    return line unless line.includes?('~')

    offset = 0
    copied_until = 0
    String.build do |io|
      while token = SIGIL_OR_STRING.match(line, offset)
        offset = token.end(0)
        next unless opener = token[1]?

        io << line[copied_until...token.begin(0)] << %q("")
        ending = sigil_end(line, token.begin(1), opener[0])
        offset = ending ? ending + 1 : line.size
        copied_until = offset
      end
      io << line[copied_until..]
    end
  end

  private def self.sigil_end(statement : String, start : Int32, opener : Char) : Int32?
    closer = SIGIL_CLOSERS[opener]? || opener
    depth = 1
    escaped = false
    Noir::JvmDelimiter.each_char_after(statement, start) do |char, index|
      if escaped
        escaped = false
      elsif char == '\\'
        escaped = true
      elsif char == closer
        depth -= 1
        return index if depth == 0
      elsif char == opener
        depth += 1
      end
    end
    nil
  end

  private def self.update_bindings(statement : String, bindings : Hash(String, Symbol)) : Nil
    if body = BODY_ASSIGN.match(statement)
      name, rhs = body[1], body[2]
      bindings.delete(name)
      if call = BODY_READ.match(rhs)
        close = Noir::JvmDelimiter.find_matching_delimiter(rhs, call.begin(1), '(', ')')
        bindings[name] = :raw if close == rhs.size - 1
      end
    elsif assignment = ASSIGN.match(statement)
      name, rhs = assignment[1], assignment[2]
      decode = DECODE.match(rhs)
      from_body = decode && bindings[decode[1]]? == :raw
      bindings.delete(name)
      bindings[name] = :json if from_body
    end
  end
end
