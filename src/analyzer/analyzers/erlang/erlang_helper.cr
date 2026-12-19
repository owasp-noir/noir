require "../../../models/file_role"

module Analyzer::Erlang
  # Shared helpers for the Erlang framework analyzers (Cowboy, Elli).
  module Helper
    extend self

    # rebar3 keeps Common Test suites (`*_SUITE.erl`) and EUnit modules
    # (`*_tests.erl`) under `test/`; they build throwaway dispatch tables
    # for `rebar3 ct`/`eunit`, never served. Takes the scan-base-relative
    # path so a checkout under a `test/` ancestor is not wiped; the suffix
    # rules still catch a scan whose base is the test directory itself.
    REBAR_TEST = Noir::FileRole::Convention.new(:test, path: %r{/test/}, name: /(?:\Atest_.*|_(?:SUITE|tests?))\.erl\z/)

    # A preprocessor directive that opens a form: at the start of a line or
    # right after the `.` ending the previous form, so several directives on
    # one line (`-ifdef(TEST). -include_lib("x"). -endif.`) are all seen.
    # `else`/`endif` leave their `.` unconsumed, because it is the opening
    # `.` of the next directive on the line.
    DIRECTIVE = /(?:\A|\.)\s*-\s*(?:(ifdef\s*\(\s*TEST\s*\))|(ifndef\s*\(\s*TEST\s*\))|(if(?:n?def)?\s*\()|(else)(?=\s*\.)|(endif)(?=\s*\.))/

    # Blank the lines of every region compiled only when TEST is defined
    # (`-ifdef(TEST). … -endif.`, or the `-else.` branch of
    # `-ifndef(TEST).`), keeping newlines so later line numbers hold. Every
    # open `-if*` is tracked so an `-else.`/`-endif.` pairs with its own
    # conditional; the `-else.` of `-ifdef(TEST).` is the branch compiled
    # without TEST, i.e. production code.
    def mask_ifdef_test(text : String) : String
      return text unless text.includes?("TEST")

      # {is a TEST conditional, current branch is TEST-only}
      frames = [] of Tuple(Bool, Bool)
      test_only_depth = 0
      result = String::Builder.new(text.bytesize)
      text.each_line(chomp: false) do |line|
        masked = test_only_depth > 0
        if line.includes?('-')
          line.scan(DIRECTIVE) do |m|
            if m[1]?
              frames << {true, true}
              test_only_depth += 1
            elsif m[2]?
              frames << {true, false}
            elsif m[3]?
              frames << {false, false}
            elsif m[4]?
              if (top = frames.last?) && top[0]
                next_test_only = !top[1]
                test_only_depth += next_test_only ? 1 : -1
                frames[-1] = {true, next_test_only}
              end
            else
              test_only_depth -= 1 if (top = frames.pop?) && top[1]
            end
            masked ||= test_only_depth > 0
          end
        end
        if masked
          result << '\n' if line.ends_with?('\n')
        else
          result << line
        end
      end
      result.to_s
    end

    # Blank out `%` line comments while PRESERVING newlines/offsets, so a
    # comment never collapses lines and shifts every later endpoint's
    # reported line number.
    #
    # Erlang has three constructs a naive `%`-to-end-of-line scan gets
    # wrong, and all three appear in real dispatch tables:
    #   * `"..."` strings — `"100%"` is not a comment.
    #   * `'...'` quoted atoms — `'GET%'`, and more commonly `'_'`.
    #   * `$c` character literals — `$%` IS the percent character, and
    #     `$'`/`$"` are quote characters that must not open a string.
    #
    # Scans UTF-8 bytes directly (all delimiters are ASCII < 0x80 and cannot
    # appear as UTF-8 continuation bytes) and copies untouched spans in bulk.
    def strip_erlang_comments(text : String) : String
      return text unless text.includes?('%')

      bytes = text.to_slice
      size = bytes.size
      result = String::Builder.new(size)
      chunk_start = 0
      i = 0

      while i < size
        b = bytes[i]

        # `$c` character literal. Consumes the following byte verbatim so
        # `$%` / `$"` / `$'` cannot be mistaken for a comment or quote.
        # `$\n` (escape sequence) takes one more byte after the backslash.
        if b == '$'.ord && i + 1 < size
          nxt = bytes[i + 1]
          i += 2
          i += 1 if nxt == '\\'.ord && i < size
          next
        end

        if b == '"'.ord || b == '\''.ord
          quote = b
          i += 1
          while i < size
            ch = bytes[i]
            if ch == '\\'.ord && i + 1 < size
              i += 2
              next
            end
            i += 1
            break if ch == quote
            # An unterminated quote must not swallow the rest of the file.
            break if ch == '\n'.ord && quote == '\''.ord
          end
          next
        end

        if b == '%'.ord
          result.write(bytes[chunk_start, i - chunk_start]) if i > chunk_start
          i += 1
          while i < size && bytes[i] != '\n'.ord
            i += 1
          end
          chunk_start = i
          next
        end

        i += 1
      end

      result.write(bytes[chunk_start, size - chunk_start]) if size > chunk_start
      result.to_s
    end

    # Erlang path matches appear both as plain strings (`"/users/:id"`)
    # and as binaries (`<<"/users/:id">>`). Both carry the same syntax.
    #
    # Segment forms, per cowboy_router:
    #   * `:name`      — a binding, i.e. a path parameter.
    #   * `[...]`      — matches all remaining segments (wildcard).
    #   * `[/optional]`— an optional segment.
    #   * `:name[...]` — a binding that also swallows the remainder.
    #
    # Returns the noir-normalized URL plus the bindings as path params.
    def parse_cowboy_path(path_match : String) : Tuple(String, Array(Param))
      params = [] of Param
      seen = Set(String).new
      rendered = [] of String

      path_match.split('/').each do |raw|
        segment = raw.strip
        next if segment.empty?

        # An optional segment `[foo]` still identifies a reachable path,
        # so emit it without the brackets rather than dropping the route.
        # Optionals nest — `"/hats/[page/[:number]]"` splits into `[page`
        # and `[:number]]` — so every delimiter has to come off, not just
        # one on each side.
        stripped = segment.lstrip('[').rstrip(']')
        next if stripped.empty?

        # `[...]` matches every remaining segment. After bracket
        # stripping both it and the `[/...]` spelling read as `...`.
        if stripped == "..."
          rendered << "*"
          next
        end

        # `:name[...]` — a binding that also consumes the remainder.
        trailing_wildcard = false
        if idx = stripped.index('[')
          trailing_wildcard = stripped[idx..].includes?("...")
          stripped = stripped[0...idx]
        end
        next if stripped.empty?

        if stripped.starts_with?(':')
          name = stripped[1..]
          unless name.empty?
            rendered << ":#{name}"
            params << Param.new(name, "", "path") if seen.add?(name)
          end
        else
          rendered << stripped
        end

        rendered << "*" if trailing_wildcard
      end

      url = rendered.empty? ? "/" : "/#{rendered.join("/")}"
      {url, params}
    end
  end
end
