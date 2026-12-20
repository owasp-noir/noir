require "../../../models/analyzer"
require "../../../miniparsers/kotlin_source_mask"
require "../../engines/kotlin_engine"
require "../../engines/cli_endpoint_support"

module Analyzer::Kotlin
  # Surfaces the command-line attack surface of Kotlin programs as `cli://`
  # endpoints: one endpoint per (sub)command with named options
  # (param_type "flag"), positional arguments ("argument") and consumed
  # environment variables ("env"). Covers clikt, kotlinx-cli and picocli
  # plus gated System.getenv reads.
  #
  # Line-scan analyzer (Go/Ruby/Rust CLI house style) merging endpoints by
  # URL. Subclasses Analyzer directly (KotlinEngine is a module) and uses
  # KotlinEngine.test_path? to skip tests.
  class Cli < Analyzer
    analyzer_for "kotlin_cli"

    include CliEndpointSupport

    # clikt: `class Serve : CliktCommand(name = "serve")` (name optional →
    # class name lower-cased).
    CLIKT_CLASS       = /\bclass\s+(\w+)\s*(?:\([^)]*\))?\s*:\s*[^{]*\bCliktCommand\b/
    CLIKT_NAME        = /CliktCommand\s*\([^)]*\bname\s*=\s*"([^"]+)"/
    CLIKT_OPTION      = /\bval\s+(\w+)\s+by\s+option\s*\(([^)]*)\)/
    CLIKT_OPTION_CALL = /\bval\s+\w+\s+by\s+option\s*\(/
    CLIKT_ARG         = /\bval\s+(\w+)\s+by\s+argument\s*\(/
    CLIKT_ENVVAR      = /\benvvar\s*=\s*"([^"]+)"/

    # kotlinx-cli.
    ARGPARSER        = /\bArgParser\s*\(\s*"([^"]+)"/
    ARGPARSER_CALL   = /\bArgParser\s*\(/
    KX_OPTION        = /\bby\s+\w*\.?option\s*\(\s*ArgType\.\w+\s*,\s*"([^"]+)"/
    KX_OPTION_CALL   = /\bby\s+\w*\.?option\s*\(\s*ArgType\.\w+\s*,/
    KX_ARGUMENT      = /\bby\s+\w*\.?argument\s*\(\s*ArgType\.\w+\s*,\s*"([^"]+)"/
    KX_ARGUMENT_CALL = /\bby\s+\w*\.?argument\s*\(\s*ArgType\.\w+\s*,/

    # picocli annotations may sit above the class/property they decorate or
    # wrap across lines when names, descriptions, or subcommands are added.
    # Match their starts and use bounded lookahead for the declaration.
    PICOCLI_COMMAND_START       = /@Command\s*\(/
    PICOCLI_NAME                = /\bname\s*=\s*"([^"]+)"/
    PICOCLI_CLASS               = /\bclass\s+(\w+)\b/
    PICOCLI_OPTION_START        = /@Option\s*\(/
    PICOCLI_PARAMS              = /@Parameters\b/
    PICOCLI_PROPERTY            = /\b(?:var|val)\s+(\w+)\s*:/
    PICOCLI_DECLARATION         = /^\s*(?:(?:lateinit|private|public|protected|internal|override|open)\s+)*(?:var|val)\s+(\w+)\s*:/
    MAX_PICOCLI_LOOKAHEAD_LINES = 64

    GET_ENV           = /\bSystem\.getenv\s*\(\s*"([^"]+)"\s*\)/
    GET_ENV_CALL      = /\bSystem\.getenv\s*\(/
    GET_ENV_CALL_TEXT = "System.getenv"

    # One precompiled `Regex.union` scan (PCRE2 JIT, auto-escapes each
    # string literal) replaces the three library-marker `String#includes?`
    # scans OR-ed with the CliktCommand/ArgParser regex fallback below —
    # this gate runs once per Kotlin file in the scan.
    LIBRARY_SIGNAL_RE = Regex.union(
      ["com.github.ajalt.clikt", "kotlinx.cli", "picocli.CommandLine",
       /:\s*CliktCommand\b/, /\bArgParser\s*\(/] of Regex | String
    )
    WEB_FRAMEWORK_RE = /\bimport\s+(?:org\.springframework|io\.ktor|org\.http4k)/

    def analyze
      endpoints = {} of String => Endpoint

      get_files_by_extension(".kt").each do |path|
        next if KotlinEngine.test_path?(base_relative_path(path))

        begin
          content = read_file_content(path)
          # A cheap raw prefilter avoids building masks for ordinary Kotlin
          # files. The structural check rejects comments and string literals.
          next unless content.matches?(LIBRARY_SIGNAL_RE)
          structure = Noir::KotlinSourceMask.visible(content)
          next unless structure.matches?(LIBRARY_SIGNAL_RE)
          code = Noir::KotlinSourceMask.code_only(content)

          binary = kotlin_binary_name(code, structure, path)
          root_url = "cli://#{binary}"
          emit_env = !structure.matches?(WEB_FRAMEWORK_RE)
          scan(code.lines, structure.lines, path, binary, root_url, endpoints, emit_env)
        rescue e
          logger.debug "Error analyzing #{path}: #{e}"
          next
        end
      end

      @result.concat(cli_endpoints(endpoints))
      @result
    end

    private def kotlin_binary_name(content : String, structure : String, path : String) : String
      return File.basename(path, ".kt") unless structure.matches?(ARGPARSER_CALL)
      if m = content.match(ARGPARSER)
        return m[1]
      end
      File.basename(path, ".kt")
    end

    private def scan(lines : Array(String), structure_lines : Array(String), path : String, binary : String,
                     root_url : String, endpoints : Hash(String, Endpoint), emit_env : Bool)
      current_url = root_url

      # picocli pending-annotation state: annotations decorate the following
      # class or property, possibly after a multi-line annotation body.
      awaiting_picocli_command = false
      pending_picocli_command_name = nil.as(String?)
      picocli_command_wait = 0
      awaiting_picocli_flag = false
      pending_picocli_flag_name = nil.as(String?)
      picocli_flag_wait = 0
      awaiting_picocli_positional = false
      picocli_positional_wait = 0

      lines.each_with_index do |line, index|
        structure_line = structure_lines[index]
        line_no = index + 1

        # Resolve any picocli annotation pending from the previous line(s). A
        # wrapped `@Command(...)` puts its class several lines below its
        # annotation, so wait (bounded) for the next class rather than
        # clearing after a single line — while staying bounded so flags never
        # leak onto a stale command if no class ever follows.
        if awaiting_picocli_command
          if m = structure_line.match(PICOCLI_CLASS)
            name = pending_picocli_command_name || m[1].downcase
            current_url = name == binary ? root_url : "#{root_url}/#{name}"
            fetch_endpoint(endpoints, current_url, path, line_no)
            awaiting_picocli_command = false
            pending_picocli_command_name = nil
          else
            picocli_command_wait += 1
            awaiting_picocli_command = false if picocli_command_wait > MAX_PICOCLI_LOOKAHEAD_LINES
          end
        end

        if awaiting_picocli_flag
          if m = structure_line.match(PICOCLI_DECLARATION)
            name = pending_picocli_flag_name || camel_to_kebab(m[1])
            fetch_endpoint(endpoints, current_url, path, line_no).push_param(Param.new(name, "", "flag"))
            awaiting_picocli_flag = false
          else
            picocli_flag_wait += 1
            awaiting_picocli_flag = false if picocli_flag_wait > 10 || structure_line.matches?(PICOCLI_CLASS)
          end
        end

        if awaiting_picocli_positional
          if m = structure_line.match(PICOCLI_DECLARATION)
            fetch_endpoint(endpoints, current_url, path, line_no).push_param(Param.new(camel_to_kebab(m[1]), "", "argument"))
            awaiting_picocli_positional = false
          else
            picocli_positional_wait += 1
            awaiting_picocli_positional = false if picocli_positional_wait > 10 || structure_line.matches?(PICOCLI_CLASS)
          end
        end

        # clikt command class: name= or the class name lower-cased; the class
        # whose name matches the binary is the root.
        if m = structure_line.match(CLIKT_CLASS)
          name = line.match(CLIKT_NAME).try(&.[1]) || m[1].downcase
          current_url = name == binary ? root_url : "#{root_url}/#{name}"
          fetch_endpoint(endpoints, current_url, path, line_no)
        end

        if structure_line.matches?(CLIKT_OPTION_CALL) && (m = line.match(CLIKT_OPTION))
          ep = fetch_endpoint(endpoints, current_url, path, line_no)
          name = option_long(m[2]) || camel_to_kebab(m[1])
          ep.push_param(Param.new(name, "", "flag"))
          # `option(..., envvar = "X")` also reads the environment; the env
          # binding belongs to the option's command, not the file's root.
          # Scan the whole line, not the `([^)]*)` option body: a `)` inside
          # an earlier help string (`help = "path (see docs)"`) truncates
          # that capture before the trailing `envvar =` is reached.
          if env = line.match(CLIKT_ENVVAR)
            ep.push_param(Param.new(env[1], "", "env"))
          end
        end
        if m = structure_line.match(CLIKT_ARG)
          fetch_endpoint(endpoints, current_url, path, line_no).push_param(Param.new(camel_to_kebab(m[1]), "", "argument"))
        end

        # kotlinx-cli (flags/args on root).
        if structure_line.matches?(KX_OPTION_CALL) && (m = line.match(KX_OPTION))
          fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new(m[1], "", "flag"))
        end
        if structure_line.matches?(KX_ARGUMENT_CALL) && (m = line.match(KX_ARGUMENT))
          fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new(m[1], "", "argument"))
        end

        # picocli: queue the annotation so it resolves against the class/
        # property it decorates. The name= is read from the (possibly
        # multi-line) annotation body; the property may sit inline on the same
        # line or on the next one.
        if structure_line.matches?(PICOCLI_COMMAND_START)
          body = picocli_join_body(lines, structure_lines, index)
          pending_picocli_command_name = body.match(PICOCLI_NAME).try(&.[1])
          awaiting_picocli_command = true
          picocli_command_wait = 0
        end
        if m = structure_line.match(PICOCLI_OPTION_START)
          long = option_long(picocli_join_body(lines, structure_lines, index))
          if pm = structure_line[m.end..].match(PICOCLI_PROPERTY)
            fetch_endpoint(endpoints, current_url, path, line_no).push_param(Param.new(long || camel_to_kebab(pm[1]), "", "flag"))
          else
            pending_picocli_flag_name = long
            awaiting_picocli_flag = true
            picocli_flag_wait = 0
          end
        end
        if m = structure_line.match(PICOCLI_PARAMS)
          if pm = structure_line[m.end..].match(PICOCLI_PROPERTY)
            fetch_endpoint(endpoints, current_url, path, line_no).push_param(Param.new(camel_to_kebab(pm[1]), "", "argument"))
          else
            awaiting_picocli_positional = true
            picocli_positional_wait = 0
          end
        end

        if emit_env
          if structure_line.matches?(GET_ENV_CALL)
            line.scan(GET_ENV) do |env_match|
              next unless structure_line[env_match.begin(0), GET_ENV_CALL_TEXT.size]? == GET_ENV_CALL_TEXT
              fetch_endpoint(endpoints, current_url, path, line_no).push_param(Param.new(env_match[1], "", "env"))
            end
          end
        end
      end
    end

    # Joins a picocli annotation body starting at the `(` on `lines[start]`
    # through the matching `)`, so a `@Command(` whose `name = "..."` wraps
    # onto a later line is still captured. The bound allows long descriptions
    # while preventing a malformed annotation from scanning the whole file.
    private def picocli_join_body(lines : Array(String), structure_lines : Array(String), start : Int32) : String
      text = String::Builder.new
      depth = 0
      started = false
      li = start
      while li < lines.size && li - start <= MAX_PICOCLI_LOOKAHEAD_LINES
        lines[li].each_char_with_index do |ch, char_index|
          structural_char = structure_lines[li][char_index]?
          if structural_char == '('
            depth += 1
            started = true
          elsif structural_char == ')'
            depth -= 1
            return text.to_s if started && depth == 0
          else
            text << ch if started && depth >= 1
          end
        end
        text << ' '
        li += 1
      end
      text.to_s
    end

    # clikt `option("-v", "--verbose")` → prefer the long name; nil when the
    # option declares no explicit names (caller falls back to the property).
    private def option_long(body : String) : String?
      tokens = [] of String
      body.scan(/"(--?[A-Za-z0-9][\w-]*)"/) { |m| tokens << m[1] }
      return if tokens.empty?
      (tokens.find(&.starts_with?("--")) || tokens.first).lstrip('-')
    end

    private def camel_to_kebab(name : String) : String
      result = String::Builder.new
      name.each_char_with_index do |ch, i|
        result << '-' if ch.uppercase? && i > 0
        result << ch.downcase
      end
      result.to_s
    end
  end
end
