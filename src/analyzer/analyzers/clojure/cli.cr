require "../../../models/analyzer"
require "../../../miniparsers/clojure_scanner"
require "../../engines/cli_endpoint_support"

module Analyzer::Clojure
  # Surfaces the command-line attack surface of Clojure programs as `cli://`
  # endpoints: clojure.tools.cli option specs, cli-matic config,
  # babashka.cli spec/dispatch tables, environ.core env lookups, and
  # *command-line-args* / (System/getenv). Line-scan, merged by URL.
  class Cli < Analyzer
    analyzer_for "clojure_cli"

    include CliEndpointSupport

    TOOLS_CLI_SPEC = /\[\s*(?:(?:"-[A-Za-z0-9]"|nil)\s+)?"--/
    MATIC_COMMAND  = /:command\s+"([^"]+)"/
    MATIC_OPTION   = /:option\s+"([A-Za-z0-9][\w-]*)"/
    NTH_ARGS       = /\(\s*nth\s+(?:\*command-line-args\*|args)\s+(\d+)/
    GET_ENV        = /\(\s*System\/getenv\s+"([^"]+)"/
    # `env` bound bare from environ.core: `(:require [environ.core :refer [env]])`.
    # Never trust an alias (`:as environ`) or an unrelated local/param named `env`.
    ENVIRON_REFER_ENV = /environ\.core\s*:refer\s*\[[^\]]*\benv\b/
    ENVIRON_ENV       = /\(\s*env\s+:([A-Za-z][\w-]*)/

    # NOTE: environ.core is intentionally absent here. It's a generic
    # 12-factor config-reading library used by web apps/workers/services just
    # as much as CLIs (same category as bare System/getenv, below) — it must
    # never gate CLI detection on its own. It only annotates params on a
    # `cli://` endpoint some OTHER marker below already established.
    MARKERS = /clojure\.tools\.cli\b|\(\s*(?:[\w.-]+\/)?parse-opts\b|\bcli-matic\b|\*command-line-args\*|\bbabashka\.cli\b/
    WEB_RE  = /\b(?:compojure|ring\.adapter|reitit|io\.pedestal|httpkit|aleph)\b/

    def analyze
      endpoints = {} of String => Endpoint
      get_files_by_extensions(Noir::ClojureScanner::CLOJURE_EXTENSIONS).each do |path|
        next if Noir::ClojureScanner.test_path?(base_relative_path(path))
        begin
          content = read_file_content(path)
          source_lines, code = Noir::ClojureScanner.mask_views(content)
          next unless code.matches?(MARKERS)
          root_url = "cli://#{cli_binary_name(path)}"
          emit_env = !code.matches?(WEB_RE)
          environ_env_ok = code.matches?(ENVIRON_REFER_ENV)
          current_url = root_url

          # babashka.cli dispatch tables are parsed structurally (brace
          # extents), not via a line-ordered sticky cursor: map literals are
          # unordered, so `:spec` can precede its own `:cmds` sibling, and a
          # stale cursor would misattribute options to the wrong (or a
          # previous) subcommand. Each `:spec` map's options are only ever
          # attributed to the `:cmds` entry that structurally encloses it.
          if code.includes?("babashka.cli")
            line_index = Noir::ClojureScanner::LineIndex.new(content)
            collect_babashka_dispatch(source_lines, code, root_url, path, line_index, endpoints)
          end

          source_lines.each_line.zip(code.each_line).with_index do |(line, code_line), index|
            line_no = index + 1
            if (m = line.match(MATIC_COMMAND)) && active_code_at?(code_line, m.byte_begin(0))
              current_url = "#{root_url}/#{m[1]}"
              fetch_endpoint(endpoints, current_url, path, line_no)
            end
            # tools.cli option vectors: ["-p" "--port PORT" ...]. `scan` so
            # several vectors on one line (and the long-only form) all surface.
            line.scan(TOOLS_CLI_SPEC) do |match|
              option_name = nil.as(String?)
              if active_code_at?(code_line, match.byte_begin(0))
                vector_end = Noir::ClojureScanner.find_matching_delimiter(line, match.byte_begin(0), '[', ']', line.bytesize)
                option_name = tools_cli_option_name(line, match.byte_begin(0), vector_end) if vector_end > match.byte_begin(0)
              end
              fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new(option_name, "", "flag")) if option_name
            end
            if (m = line.match(MATIC_OPTION)) && active_code_at?(code_line, m.byte_begin(0))
              fetch_endpoint(endpoints, current_url, path, line_no).push_param(Param.new(m[1], "", "flag"))
            end
            if (m = line.match(NTH_ARGS)) && active_code_at?(code_line, m.byte_begin(0))
              fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new("arg#{m[1]}", "", "argument"))
            end
            if emit_env
              line.scan(GET_ENV) do |em|
                if active_code_at?(code_line, em.byte_begin(0))
                  fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new(em[1], "", "env"))
                end
              end
              # environ.core: (env :database-url) reads DATABASE_URL (env var,
              # system property, or .lein-env) — surface the conventional
              # upper-snake env var name it resolves to. Only once we've
              # confirmed `env` is actually environ.core's var (environ_env_ok),
              # never for an aliased require or an unrelated `env` binding.
              if environ_env_ok
                line.scan(ENVIRON_ENV) do |em|
                  if active_code_at?(code_line, em.byte_begin(0))
                    fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new(em[1].upcase.gsub('-', '_'), "", "env"))
                  end
                end
              end
            end
          end
        rescue e
          logger.debug "Error analyzing #{path}: #{e}"
          next
        end
      end
      @result.concat(cli_endpoints(endpoints))
      @result
    end

    private def cli_binary_name(path : String) : String
      stem = File.basename(path, File.extname(path))
      if stem == "core" || stem == "main" || stem == "cli" || stem == "app"
        if name = cli_directory_binary_name(path)
          return name
        end
      end
      stem
    end

    private def active_code_at?(code_line : String, offset : Int32) : Bool
      return false unless 0 <= offset < code_line.bytesize
      !code_line.byte_at(offset).unsafe_chr.whitespace?
    end

    private def tools_cli_option_name(source : String, vector_open : Int32, vector_end : Int32) : String?
      first, after_first = Noir::ClojureScanner.read_form_token(source, vector_open + 1, vector_end)
      return if first.empty?
      option = first
      if first == "nil" || (first.starts_with?("\"-") && !first.starts_with?("\"--"))
        option, _ = Noir::ClojureScanner.read_form_token(source, after_first, vector_end)
      end
      return unless option.starts_with?('"')
      literal = Noir::ClojureScanner.decode_string_literal(option)
      literal.match(/\A--([A-Za-z0-9][\w-]*)/).try(&.[1])
    end

    # Finds every babashka.cli dispatch-table entry (`{:cmds [...] :spec {...}}`)
    # by brace extent rather than line order, then attributes each `:spec`
    # map's options only to the entry that structurally contains it.
    private def collect_babashka_dispatch(content : String, code : String, root_url : String, path : String,
                                          line_index : Noir::ClojureScanner::LineIndex,
                                          endpoints : Hash(String, Endpoint)) : Nil
      pairs = brace_pairs(content)

      entries = [] of {Int32, Int32, String}
      code.scan(/:cmds\s+\[/) do |m|
        match_start = m.byte_begin(0)
        vector_open = m.byte_end(0) - 1
        vector_close = Noir::ClojureScanner.find_matching_delimiter(content, vector_open, '[', ']', content.bytesize)
        next if vector_close <= vector_open
        match_end = vector_close + 1
        segments = command_segments(content, vector_open + 1, vector_close)
        next if segments.empty?
        enclosing = pairs.select { |(o, c)| o <= match_start && c >= match_end }.min_by? { |(o, c)| c - o }
        next unless enclosing
        o, c = enclosing
        entries << {o, c, segments.join("/")}
      end

      # A dispatch entry surfaces its `cli://root/cmd` endpoint even if its
      # `:spec` map is empty/absent (e.g. a bare `help` subcommand).
      entries.each do |(o, _, segments)|
        fetch_endpoint(endpoints, "#{root_url}/#{segments}", path, Noir::ClojureScanner.line_number_for(content, o, line_index: line_index))
      end

      code.scan(/:spec\s*(\{)/) do |m|
        spec_open = m.byte_begin(1)
        spec_close = Noir::ClojureScanner.find_matching_delimiter(content, spec_open, '{', '}', content.bytesize)
        next if spec_close <= spec_open
        owner = entries.find { |(o, c, _)| o <= spec_open && spec_close <= c }
        target_url = owner ? "#{root_url}/#{owner[2]}" : root_url
        spec_options(content, spec_open, spec_close).each do |(opt_name, key_pos)|
          fetch_endpoint(endpoints, target_url, path, Noir::ClojureScanner.line_number_for(content, key_pos, line_index: line_index)).push_param(Param.new(opt_name, "", "flag"))
        end
      end
    end

    private def command_segments(content : String, start : Int32, limit : Int32) : Array(String)
      segments = [] of String
      i = Noir::ClojureScanner.skip_ws_and_comments(content, start, limit)
      while i < limit
        token, after = Noir::ClojureScanner.read_form_token(content, i, limit)
        break if token.empty?
        segments << Noir::ClojureScanner.decode_string_literal(token) if token.starts_with?('"')
        break if after <= i
        i = Noir::ClojureScanner.skip_ws_and_comments(content, after, limit)
      end
      segments
    end

    # Direct (depth-1) `:key {...}` children of a `:spec` map — i.e. the
    # option entries themselves, never a nested sub-map inside one of those
    # option entries (e.g. babashka.cli's `:validate {:fn ... :ex-msg ...}`).
    # Matching the general `:key {...}` shape (not requiring `:coerce`) also
    # picks up untyped/default-string options like `{:desc "..."}`.
    private def spec_options(content : String, spec_open : Int32, spec_close : Int32) : Array({String, Int32})
      results = [] of {String, Int32}
      i = spec_open + 1
      depth = 1
      while i < spec_close
        char = content.byte_at(i).unsafe_chr
        case char
        when ';'
          i = Noir::ClojureScanner.skip_comment(content, i, spec_close)
        when '"'
          i = Noir::ClojureScanner.skip_string(content, i, spec_close)
        when '\\'
          i = Noir::ClojureScanner.skip_char_literal(content, i, spec_close)
        when '{'
          depth += 1
        when '}'
          depth -= 1
        when ':'
          if depth == 1
            rest = content.byte_slice(i, spec_close - i)
            if km = rest.match(/\A:([A-Za-z][\w-]*)\s*\{/)
              results << {km[1], i}
            end
          end
        end
        i += 1
      end
      results
    end

    # Every matched `{...}` pair in `content`, as byte-offset (open, close).
    private def brace_pairs(content : String) : Array({Int32, Int32})
      pairs = [] of {Int32, Int32}
      stack = [] of Int32
      i = 0
      limit = content.bytesize
      while i < limit
        char = content.byte_at(i).unsafe_chr
        case char
        when ';'
          i = Noir::ClojureScanner.skip_comment(content, i, limit)
        when '"'
          i = Noir::ClojureScanner.skip_string(content, i, limit)
        when '\\'
          i = Noir::ClojureScanner.skip_char_literal(content, i, limit)
        when '{'
          stack.push(i)
        when '}'
          if open = stack.pop?
            pairs << {open, i}
          end
        end
        i += 1
      end
      pairs
    end
  end
end
