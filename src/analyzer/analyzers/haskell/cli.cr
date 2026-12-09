require "../../../models/analyzer"
require "../../engines/cli_endpoint_support"

module Analyzer::Haskell
  # Surfaces the command-line attack surface of Haskell programs as `cli://`
  # endpoints: optparse-applicative (long/argument/command), turtle
  # (Turtle.Options: optText/optInt/optPath/switch/arg/argText) plus getEnv
  # reads. Line-scan, merged by URL.
  class Cli < Analyzer
    analyzer_for "haskell_cli"

    include CliEndpointSupport

    LONG     = /(?<![A-Za-z0-9_'])long\s+"([A-Za-z0-9][\w-]*)"/
    ARGUMENT = /(?<![A-Za-z0-9_'])argument\b.*?\bmetavar\s+"([A-Za-z0-9][\w-]*)"/
    COMMAND  = /(?<![A-Za-z0-9_'])command\s+"([A-Za-z0-9][\w-]*)"/
    GET_ENV  = /(?<![A-Za-z0-9_'])(?:getEnv|lookupEnv)\s+"([A-Za-z0-9_]\w*)"/

    # Turtle.Options: optText/optInt/optPath/... and switch take the flag
    # name as their own first quoted argument (no `long "..."` wrapper),
    # so these need dedicated regexes distinct from LONG above.
    TURTLE_OPT = /(?<![A-Za-z0-9_'])opt(?:Text|Int|Integer|Double|Path|Read|Bool)\s+"([A-Za-z0-9][\w-]*)"/
    # `switch` is a bare, extremely common Haskell identifier (also used by
    # optparse-applicative itself, and as a plain string-pattern dispatch
    # function). Real Turtle usage is always the full 3-argument shape
    # `switch "name" 'c' "desc"`; require the trailing short-char + description
    # so we don't fire on unrelated `switch "x" = ...` equations.
    TURTLE_SWITCH = /(?<![A-Za-z0-9_'])switch\s+"([A-Za-z0-9][\w-]*)"\s+'.'\s+"[^"]*"/
    # argText plus the type-suffixed positional combinators, mirroring the
    # TURTLE_OPT alternation above.
    TURTLE_ARG = /(?<![A-Za-z0-9_'])arg(?:Text|Int|Integer|Double|Read|Path)\s+"([A-Za-z0-9][\w-]*)"/
    # `arg` (the generic reader-based combinator) is an even more common bare
    # word than `switch` (ordinary local variables/parameters are routinely
    # named `arg`). Real usage is always `arg <reader> "name" "desc"`: the
    # reader is an identifier/qualified-name or a parenthesized expression,
    # and BOTH the name and description string literals are required -- a
    # stray `f arg x "str"` call/comment only has one trailing string and
    # won't match.
    TURTLE_ARG_FN = /(?<![A-Za-z0-9_'])arg\s+(?:[A-Za-z_][\w.']*|\([^()]*\))\s+"([A-Za-z0-9][\w-]*)"\s+"[^"]*"/

    # System.Console.GetOpt: `Option "i" ["include"] ...` or `Option ['v'] ["verbose", "debug"] ...`
    GETOPT_MARKER = /\bimport\s+(?:qualified\s+)?System\.Console\.GetOpt\b/
    GETOPT_OPTION = /(?<![A-Za-z0-9_'])Option\s+(?:"[^"]*"|\[[^\]]*\])\s+\[([^\]]+)\]/
    QUOTED_FLAG   = /"([A-Za-z0-9][\w-]*)"/

    # Turtle re-exports Turtle.Options from the top-level Turtle module,
    # which is used pervasively for plain shell scripting too, so gate on
    # either the qualified submodule import or an explicit `options` name
    # in the unqualified import list, never a bare `import Turtle`.
    TURTLE_MARKERS = /\bimport\s+(?:qualified\s+)?Turtle\.Options\b|\bimport\s+(?:qualified\s+)?Turtle\b\s*\([^)]*\boptions\b[^)]*\)/

    MARKERS = /\bimport\s+(?:qualified\s+)?Options\.Applicative\b|\b(?:execParser|strOption|subparser|hsubparser)\b|\bimport\s+(?:qualified\s+)?System\.Console\.(?:GetOpt|CmdArgs)\b|\bgetArgs\b|#{TURTLE_MARKERS}/
    WEB_RE  = /\bimport\s+(?:qualified\s+)?(?:Web\.Scotty|Servant|Yesod|Network\.Wai)\b/

    def analyze
      endpoints = {} of String => Endpoint
      [".hs", ".lhs"].each do |ext|
        get_files_by_extension(ext).each do |path|
          next if file_role(path, Noir::FileRole::CLI_SPEC, Noir::FileRole::HASKELL_TEST_DIR).test?
          next unless File.exists?(path)
          begin
            content = read_file_content(path)
            next unless content.matches?(MARKERS)
            next if file_role(path, Noir::FileRole::HASKELL_TEST_FILE, content: content).test?

            root_url = "cli://#{cli_binary_name(path)}"
            emit_env = !content.matches?(WEB_RE)
            has_getopt = content.matches?(GETOPT_MARKER)
            # Strip both `--` line comments and nested `{- -}` block comments
            # while preserving line numbers so commented-out options never leak.
            cleaned = Helper.strip_haskell_comments(content)

            cleaned.each_line.with_index do |line, index|
              line_no = index + 1
              # optparse-applicative defines subcommand option parsers in
              # separate top-level bindings, so a sticky cursor would
              # misattribute later root globals. Scope a `command "x"` only to
              # options on the SAME line (the common inline shape); otherwise
              # attribute to the root.
              target = root_url
              if cmd = line.match(COMMAND)
                target = "#{root_url}/#{cmd[1]}"
                fetch_endpoint(endpoints, target, path, line_no)
              end
              line.scan(LONG) do |match|
                fetch_endpoint(endpoints, target, path, line_no).push_param(Param.new(match[1], "", "flag"))
              end
              line.scan(ARGUMENT) do |match|
                fetch_endpoint(endpoints, target, path, line_no).push_param(Param.new(match[1].downcase, "", "argument"))
              end
              line.scan(TURTLE_OPT) do |match|
                fetch_endpoint(endpoints, target, path, line_no).push_param(Param.new(match[1], "", "flag"))
              end
              line.scan(TURTLE_SWITCH) do |match|
                fetch_endpoint(endpoints, target, path, line_no).push_param(Param.new(match[1], "", "flag"))
              end
              line.scan(TURTLE_ARG) do |match|
                fetch_endpoint(endpoints, target, path, line_no).push_param(Param.new(match[1], "", "argument"))
              end
              line.scan(TURTLE_ARG_FN) do |match|
                fetch_endpoint(endpoints, target, path, line_no).push_param(Param.new(match[1], "", "argument"))
              end
              if has_getopt && line.includes?("Option")
                line.scan(GETOPT_OPTION) do |gm|
                  gm[1].scan(QUOTED_FLAG) do |fm|
                    fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new(fm[1], "", "flag"))
                  end
                end
              end
              if emit_env
                line.scan(GET_ENV) { |em| fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new(em[1], "", "env")) }
              end
            end
          rescue e
            logger.debug "Error analyzing #{path}: #{e}"
            next
          end
        end
      end
      @result.concat(cli_endpoints(endpoints))
      @result
    end

    private def cli_binary_name(path : String) : String
      stem = File.basename(path, File.extname(path))
      if stem == "Main" || stem == "main" || stem == "Cli" || stem == "App"
        if name = cli_directory_binary_name(path)
          return name
        end
      end
      stem
    end
  end
end
