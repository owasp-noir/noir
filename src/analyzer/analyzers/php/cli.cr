require "../../../models/analyzer"
require "../../engines/php_engine"
require "../../engines/cli_endpoint_support"

module Analyzer::Php
  # Surfaces the command-line attack surface of PHP programs as `cli://`
  # endpoints: one endpoint per (sub)command with named options
  # (param_type "flag"), positional arguments ("argument") and consumed
  # environment variables ("env"). Covers Symfony Console, Laravel Artisan
  # (`$signature`), Robo (`@command` docblocks) and WP-CLI, plus builtin
  # getopt / $argv / $_ENV / getenv.
  #
  # Line-scan analyzer (Go/Ruby/Rust CLI house style) merging endpoints by
  # URL. Subclasses Analyzer directly (PhpEngine is abstract) and reuses
  # PhpEngine.test_path? to skip tests.
  class Cli < Analyzer
    analyzer_for "php_cli"

    include CliEndpointSupport

    SET_NAME = /\$this->setName\s*\(\s*['"]([^'"]+)['"]/
    # `->setName('…')` on its own line. The receiver is resolved by walking
    # the fluent chain back to `$this`.
    CHAINED_SET_NAME = /\A\s*->\s*setName\s*\(\s*['"]([^'"]+)['"]/
    DEFAULT_NAME     = /protected\s+(?:static\s+)?\$defaultName\s*=\s*['"]([^'"]+)['"]/
    # Positional name only: `#[AsCommand('app:x', …)]`. A named argument
    # such as `description:` or `aliases:` must not lend its string.
    AS_COMMAND_POSITIONAL = /#\[\s*AsCommand\s*\(\s*['"]([^'"]+)['"]/
    # `name: 'app:x'` after other arguments, over one line or several.
    AS_COMMAND_NAMED = /#\[\s*AsCommand\s*\([\s\S]*?\bname\s*:\s*['"]([^'"]+)['"]/
    AS_COMMAND_OPEN  = /#\[\s*AsCommand\s*\(/
    ARGUMENT_ACCESS  = /(?:->\s*addArgument|\$input->getArgument)\s*\(\s*['"]([^'"]+)['"]/
    OPTION_ACCESS    = /(?:->\s*addOption|\$input->getOption)\s*\(\s*['"]([^'"]+)['"]/

    GETOPT     = /\bgetopt\s*\(\s*(['"])([^'"]*)\1\s*(?:,\s*\[([^\]]*)\])?/
    ARGV_INDEX = /\$argv\s*\[\s*(\d+)\s*\]/
    # `$_ENV['X'] = v` (plain assignment) is a write, not input; `==`,
    # `??=` and `.=` still read or keep it.
    ENV_BRACKET = /\$_ENV\s*\[\s*['"]([^'"]+)['"]\s*\](?!\s*=(?![=>]))/
    GETENV      = /\bgetenv\s*\(\s*['"]([^'"]+)['"]/

    WEB_FRAMEWORK_RE = /\buse\s+(?:Illuminate\\(?:Foundation|Http|Routing)|Symfony\\Bundle\\FrameworkBundle|Symfony\\Component\\HttpFoundation|Symfony\\Component\\HttpKernel|Slim\\(?:App|Factory)|Laminas\\(?:Mvc|Mezzio)|Mezzio\\|Cake\\(?:Routing|Http)|Hyperf\\HttpServer)\b|extends\s+AbstractController\b/

    # Laravel Artisan: `protected $signature = '...'`. The value is the
    # Symfony-Console-flavored mini-grammar Artisan parses itself:
    # `name {arg} {arg? : desc} {arg=default} {--flag} {--flag=default : desc}`.
    ARTISAN_SIGNATURE      = /protected\s+(?:static\s+)?\$signature\s*=\s*(['"])((?:\\.|(?!\1).)*)\1/
    ARTISAN_SIGNATURE_DECL = /protected\s+(?:static\s+)?\$signature\s*=/
    ARTISAN_TOKEN          = /\{\s*([^{}]*?)\s*\}/

    # Robo (consolidation/Robo task runner): a `@command <name>` docblock
    # tag binds to the *very next* method signature only — never sticky.
    ROBO_MARKER        = /Robo\\Tasks\b/
    ROBO_COMMAND_TAG   = /@command\s+(\S+)/
    ROBO_FUNCTION_LINE = /\bfunction\s+\w+\s*\(([^)]*)\)/

    # WP-CLI: `WP_CLI::add_command('foo bar', 'Foo_Bar_Command')` registers
    # a class as a command. Only the method whose OWN signature is the
    # conventional `($args, $assoc_args)` callback is scanned for params —
    # never the whole class body.
    WP_MARKER            = /WP_CLI(?:_Command)?\b/
    WP_ADD_COMMAND       = /WP_CLI::add_command\s*\(\s*(['"])((?:\\.|(?!\1).)*)\1\s*,\s*(?:new\s+)?['"]?(\w+)/
    WP_CLASS_LINE        = /\bclass\s+(\w+)/
    WP_METHOD_LINE       = /\bfunction\s+\w+\s*\((?=[^)]*\$args\b)(?=[^)]*\$assoc_args\b)[^)]*\)/
    WP_ARGS_INDEX        = /\$args\s*\[\s*(\d+)\s*\]/
    WP_ASSOC_ARG_BRACKET = /\$assoc_args\s*\[\s*['"]([^'"]+)['"]\s*\]/
    WP_FLAG_VALUE        = /get_flag_value\s*\(\s*\$assoc_args\s*,\s*['"]([^'"]+)['"]/

    # Cheap file-level reject before the precise multi-regex evidence
    # check. Every accepted CLI shape contains at least one of these
    # literals.
    CLI_HINT_RE = Regex.union(
      "Symfony\\Component\\Console",
      # Mirror cli_evidence?'s /extends\s+Command/ — a literal single space
      # would let this superset gate reject a `extends<TAB>Command` file that
      # the precise check would accept.
      /extends\s+Command/,
      "AsCommand",
      "getopt",
      "$argv",
      "League\\CLImate",
      "Minicli\\",
      "$signature",
      "Robo\\Tasks",
      "WP_CLI",
    )

    def analyze
      endpoints = {} of String => Endpoint

      get_files_by_extension(".php").each do |path|
        next if PhpEngine.test_path?(base_relative_path(path))

        begin
          raw = read_file_content(path)
          next unless raw.matches?(CLI_HINT_RE)
          # Commented-out options and env reads are not code. Robo's
          # `@command` tag lives in a docblock, so it alone reads the raw text.
          lexer = Noir::PhpLexer.new(raw)
          content = lexer.without_comments(keep_docblocks: false)
          code = lexer.masked.join
          next unless cli_evidence?(code)

          binary = php_binary_name(path)
          root_url = "cli://#{binary}"
          emit_env = !code.matches?(WEB_FRAMEWORK_RE)
          has_artisan = code.matches?(ARTISAN_SIGNATURE_DECL)
          has_robo = code.matches?(ROBO_MARKER)
          has_wp = code.matches?(WP_MARKER)
          lines = content.lines
          offsets = Noir::CharOffsets.new(content)
          line_starts = line_start_bytes(content)

          scan(lines, path, root_url, endpoints, emit_env, lexer, offsets, line_starts)
          scan_artisan(lines, path, root_url, endpoints, lexer, offsets, line_starts) if has_artisan
          scan_robo(raw.lines, path, root_url, endpoints) if has_robo
          scan_wp_cli(lines, path, root_url, endpoints, lexer, offsets, line_starts) if has_wp
        rescue e
          logger.debug "Error analyzing #{path}: #{e}"
          next
        end
      end

      @result.concat(cli_endpoints(endpoints))
      @result
    end

    private def cli_evidence?(code : String) : Bool
      code.includes?("Symfony\\Component\\Console") || code.matches?(/\bextends\s+Command\b/) ||
        code.matches?(AS_COMMAND_OPEN) || code.matches?(/\bgetopt\s*\(/) || code.matches?(/\$argv\s*\[/) ||
        code.includes?("League\\CLImate") || code.includes?("Minicli\\") ||
        code.matches?(ARTISAN_SIGNATURE_DECL) || code.matches?(ROBO_MARKER) ||
        code.matches?(WP_MARKER) || code.matches?(/extends\s+WP_CLI_Command\b/)
    end

    # `->setName(...)` names the command when the fluent chain starts at
    # `$this`, including a call in between (`->setDescription()->setName()`).
    # Another object's chain (`$entry->setName()`) does not.
    private def chained_set_name(lines : Array(String), index : Int32, lexer : Noir::PhpLexer,
                                 offsets : Noir::CharOffsets, line_start_byte : Int32) : String?
      match = lines[index].match(CHAINED_SET_NAME)
      return unless match && executable_at?(lexer, offsets, line_start_byte, match)
      name = match[1]
      cursor = index - 1
      while cursor >= 0 && index - cursor <= 16
        line = lines[cursor].strip
        cursor -= 1
        next if line.empty?
        return name if line == "$this" || line.starts_with?("$this->")
        # The inside of a call started on `$this` or `->`: a string or a `)`.
        next if line.starts_with?("->") || line.starts_with?(")") || line.starts_with?("'") || line.starts_with?("\"")
        return
      end
      nil
    end

    # The `#[AsCommand(...)]` that starts on this line, through the `)` that
    # closes it. A `name:` past a long `aliases:` list still belongs to it.
    private def as_command_attribute(lines : Array(String), index : Int32) : String?
      return unless lines[index].matches?(AS_COMMAND_OPEN)
      last = index
      depth = 0
      started = false
      while last < lines.size
        lines[last].each_char do |char|
          case char
          when '('
            depth += 1
            started = true
          when ')'
            depth -= 1 if started && depth > 0
          end
        end
        break if started && depth == 0
        break if last - index >= 40
        last += 1
      end
      lines[index..last].join("\n")
    end

    # The command name an `#[AsCommand(...)]` declares. A quoted `name:` wins.
    # Otherwise only a positional string does: `description:` or `aliases:`
    # is not the name, and neither is `name: self::NAME`. The Command
    # constructor splits the literal on `|`: the first part is the name and
    # the rest are aliases, and an empty first part hides the command under
    # the next one.
    private def as_command_name(lines : Array(String), index : Int32) : String?
      return unless attribute = as_command_attribute(lines, index)
      declared = attribute.match(AS_COMMAND_NAMED).try(&.[1]) ||
                 attribute.match(AS_COMMAND_POSITIONAL).try(&.[1])
      return unless declared
      parts = declared.split('|')
      parts.first.empty? && parts.size > 1 ? parts[1] : parts.first
    end

    private def php_binary_name(path : String) : String
      base = @base_path.empty? ? File.dirname(path) : @base_path
      name = File.basename(Noir::PathScope.expand(base))
      name.empty? ? File.basename(path, ".php") : name
    end

    private def scan(lines : Array(String), path : String, root_url : String,
                     endpoints : Hash(String, Endpoint), emit_env : Bool,
                     lexer : Noir::PhpLexer, offsets : Noir::CharOffsets,
                     line_starts : Array(Int32))
      current_url = root_url

      lines.each_with_index do |line, index|
        line_no = index + 1
        line_start_byte = line_starts[index]

        # Symfony command name (setName / $defaultName / #[AsCommand]).
        set_name = line.match(SET_NAME).try { |m| m[1] if executable_at?(lexer, offsets, line_start_byte, m) }
        default_name = line.match(DEFAULT_NAME).try { |m| m[1] if executable_at?(lexer, offsets, line_start_byte, m) }
        attribute_name = line.match(AS_COMMAND_OPEN).try do |m|
          as_command_name(lines, index) if executable_at?(lexer, offsets, line_start_byte, m)
        end
        chained_name = chained_set_name(lines, index, lexer, offsets, line_start_byte)
        if name = set_name || chained_name || default_name || attribute_name
          current_url = "#{root_url}/#{name}"
          fetch_endpoint(endpoints, current_url, path, line_no)
        end

        line.scan(OPTION_ACCESS) do |option_match|
          next unless executable_at?(lexer, offsets, line_start_byte, option_match)
          fetch_endpoint(endpoints, current_url, path, line_no).push_param(Param.new(option_match[1], "", "flag"))
        end
        line.scan(ARGUMENT_ACCESS) do |argument_match|
          next unless executable_at?(lexer, offsets, line_start_byte, argument_match)
          fetch_endpoint(endpoints, current_url, path, line_no).push_param(Param.new(argument_match[1], "", "argument"))
        end

        # builtin getopt: short spec + optional long-opt array (root flags).
        if m = line.match(GETOPT).try { |match| match if executable_at?(lexer, offsets, line_start_byte, match) }
          parse_getopt_short(m[2], fetch_endpoint(endpoints, root_url, path, line_no))
          if longs = m[3]?
            longs.scan(/['"]([^'"]+)['"]/) do |lm|
              fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new(lm[1].rstrip(':'), "", "flag"))
            end
          end
        end

        line.scan(ARGV_INDEX) do |arg_match|
          next unless executable_at?(lexer, offsets, line_start_byte, arg_match)
          # $argv[0] is the script name, not input.
          unless arg_match[1] == "0"
            fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new("arg#{arg_match[1]}", "", "argument"))
          end
        end

        if emit_env
          line.scan(ENV_BRACKET) do |em|
            next unless executable_at?(lexer, offsets, line_start_byte, em)
            fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new(em[1], "", "env"))
          end
          line.scan(GETENV) do |em|
            next unless executable_at?(lexer, offsets, line_start_byte, em)
            fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new(em[1], "", "env"))
          end
        end
      end
    end

    private def executable_at?(lexer : Noir::PhpLexer, offsets : Noir::CharOffsets,
                               line_start_byte : Int32, match : Regex::MatchData) : Bool
      lexer.in_code?(offsets.char(line_start_byte + match.byte_begin(0)))
    end

    private def line_start_bytes(content : String) : Array(Int32)
      starts = [0]
      content.to_slice.each_with_index do |byte, index|
        starts << index + 1 if byte == '\n'.ord.to_u8
      end
      starts
    end

    # Laravel Artisan `protected $signature = '...'` mini-grammar. The
    # first whitespace-delimited token is the command name; every
    # `{...}` token after it is an argument (or `--`-prefixed option).
    # Each token may carry an idiomatic ` : description` suffix that must
    # be stripped before any of the `=`/`?`/`*` modifier handling, or the
    # extracted name ends up containing the whole description string.
    private def scan_artisan(lines : Array(String), path : String, root_url : String,
                             endpoints : Hash(String, Endpoint), lexer : Noir::PhpLexer,
                             offsets : Noir::CharOffsets, line_starts : Array(Int32))
      lines.each_with_index do |line, index|
        line_no = index + 1
        m = line.match(ARTISAN_SIGNATURE)
        if m && executable_at?(lexer, offsets, line_starts[index], m)
          parse_artisan_signature(m[2], path, root_url, endpoints, line_no)
        end
      end
    end

    private def parse_artisan_signature(signature : String, path : String, root_url : String,
                                        endpoints : Hash(String, Endpoint), line_no : Int32)
      parts = signature.strip.split(/\s+/, 2)
      name = parts[0]?
      return if name.nil? || name.empty?

      url = "#{root_url}/#{name}"
      endpoint = fetch_endpoint(endpoints, url, path, line_no)
      return if parts.size < 2

      parts[1].scan(ARTISAN_TOKEN) do |tm|
        token = tm[1].strip
        next if token.empty?

        # Strip the ` : description` suffix first — everything downstream
        # (option/default/modifier parsing) must see only the bare token.
        token = token.split(/\s*:\s*/, 2)[0].strip
        next if token.empty?

        is_option = token.starts_with?("--")
        token = token[2..] if is_option
        # `{--Q|queue}` shortcut syntax: keep the long form.
        token = token.split('|').last if token.includes?('|')
        # Strip default value (`name=default`) and optional/array markers.
        token = token.split('=', 2)[0]
        token = token.rstrip("?*")
        token = token.strip
        next if token.empty?

        endpoint.push_param(Param.new(token, "", is_option ? "flag" : "argument"))
      end
    end

    # Robo (`consolidation/robo`) `@command <name>` docblock tag. It binds
    # ONLY to the very next `function` signature encountered — never left
    # sticky across the rest of the file — so an untagged helper method
    # (or a constructor preceding the first tagged command) never inherits
    # another command's params.
    private def scan_robo(lines : Array(String), path : String, root_url : String,
                          endpoints : Hash(String, Endpoint))
      pending_command : String? = nil

      lines.each_with_index do |line, index|
        line_no = index + 1

        if m = line.match(ROBO_COMMAND_TAG)
          pending_command = m[1]
          next
        end

        next unless cmd = pending_command
        next unless m = line.match(ROBO_FUNCTION_LINE)

        url = "#{root_url}/#{cmd}"
        endpoint = fetch_endpoint(endpoints, url, path, line_no)
        m[1].scan(/\$(\w+)/) do |pm|
          endpoint.push_param(Param.new(pm[1], "", "argument"))
        end
        # Consumed — a later untagged function must not reuse this command.
        pending_command = nil
      end
    end

    # WP-CLI class-command registration. `WP_CLI::add_command('name',
    # 'ClassName')` may appear before OR after the class body
    # (declare-then-register is idiomatic), so registrations and param
    # extraction are collected independently and reconciled at the end.
    # Params are only ever read from the method whose own parameter list
    # is the conventional `($args, $assoc_args)` callback signature —
    # never from unrelated methods elsewhere in the same class.
    private def scan_wp_cli(lines : Array(String), path : String, root_url : String,
                            endpoints : Hash(String, Endpoint), lexer : Noir::PhpLexer,
                            offsets : Noir::CharOffsets, line_starts : Array(Int32))
      registrations = [] of {String, String, Int32}
      class_params = Hash(String, Array(Param)).new

      current_class : String? = nil
      index = 0
      while index < lines.size
        line = lines[index]
        line_start_byte = line_starts[index]

        if m = line.match(WP_CLASS_LINE).try { |match| match if executable_at?(lexer, offsets, line_start_byte, match) }
          current_class = m[1]
        end

        method_match = line.match(WP_METHOD_LINE).try { |match| match if executable_at?(lexer, offsets, line_start_byte, match) }
        if (cls = current_class) && method_match
          body, consumed = extract_brace_body(lines, index)
          params = class_params[cls] ||= [] of Param
          body.each_line do |body_line|
            body_line.scan(WP_ARGS_INDEX) { |am| params << Param.new("arg#{am[1]}", "", "argument") }
            body_line.scan(WP_ASSOC_ARG_BRACKET) { |am| params << Param.new(am[1], "", "flag") }
            body_line.scan(WP_FLAG_VALUE) { |am| params << Param.new(am[1], "", "flag") }
          end
          index += consumed
          next
        end

        if m = line.match(WP_ADD_COMMAND).try { |match| match if executable_at?(lexer, offsets, line_start_byte, match) }
          registrations << {m[2], m[3], index + 1}
        end

        index += 1
      end

      registrations.each do |(cmd_name, cls, reg_line_no)|
        params = class_params[cls]?
        next unless params

        url = "#{root_url}/#{cmd_name}"
        endpoint = fetch_endpoint(endpoints, url, path, reg_line_no)
        params.each { |p| endpoint.push_param(p) }
      end
    end

    # Char-level brace matcher starting at `lines[start_index]`. Returns
    # the `{...}` body text (including braces) and the number of lines it
    # spans, so single-line method bodies (`function bar(...) { ... }`,
    # the common WP-CLI style) are handled the same as multi-line ones.
    private def extract_brace_body(lines : Array(String), start_index : Int32) : {String, Int32}
      depth = 0
      started = false
      body = String::Builder.new
      idx = start_index

      while idx < lines.size
        lines[idx].each_char do |ch|
          if ch == '{'
            depth += 1
            started = true
          elsif ch == '}'
            depth -= 1
          end
          body << ch if started
        end
        body << '\n'
        idx += 1
        break if started && depth <= 0
      end

      {body.to_s, idx - start_index}
    end

    private def parse_getopt_short(spec : String, endpoint : Endpoint)
      spec.each_char do |ch|
        next if ch == ':'
        endpoint.push_param(Param.new(ch.to_s, "", "flag"))
      end
    end
  end
end
