require "../../../miniparsers/scala_syntax"
require "../../../models/analyzer"
require "../../engines/cli_endpoint_support"
require "../../../minilexers/scala_lexer"

module Analyzer::Scala
  # Surfaces the command-line attack surface of Scala programs as `cli://`
  # endpoints: scopt/decline (options/args/subcommands), Scallop
  # (ScallopConf options/args/subcommands), com.twitter.app (flags), and
  # sys.env reads. Library markers disambiguate overlapping option calls.
  class Cli < Analyzer
    analyzer_for "scala_cli"

    include CliEndpointSupport

    SCOPT_DECLINE_MARKER = /\bscopt\b|\bOParser\b|\bcom\.monovore\.decline\b|\bOpts\.(?:option|flag|argument|arguments)\b|\bmainargs\b/
    SCALLOP_MARKER       = /\borg\.rogach\.scallop\b|\bScallopConf\b/
    TWITTER_MARKER       = /\bcom\.twitter\.app\b/
    MARKERS              = /\bscopt\b|\bOParser\b|\bcom\.monovore\.decline\b|\bOpts\.(?:option|flag|argument|arguments)\b|\bmainargs\b|\borg\.rogach\.scallop\b|\bScallopConf\b|\bcom\.twitter\.app\b/
    WEB_RE               = /\bimport\s+(?:akka\.http|org\.apache\.pekko\.http|play\.api|org\.http4s|cask|com\.twitter\.finatra|com\.linecorp\.armeria|zhttp|zio\.http)\b/
    CLI_TEST_SOURCES     = Noir::FileRole::Convention.new(:test, path: Regex.union("/test/", "/it/", "spec.scala", "test.scala"), lowercase_path: true)

    def analyze
      endpoints = {} of String => Endpoint
      get_files_by_extension(".scala").each do |path|
        next if file_role(path, CLI_TEST_SOURCES).test?
        begin
          content = read_file_content(path)
          next unless content.matches?(MARKERS)
          root_url = "cli://#{cli_binary_name(path)}"
          emit_env = !content.matches?(WEB_RE)

          source = Noir::ScalaLexer.new(content).code.join
          scopt = source.matches?(SCOPT_DECLINE_MARKER)
          scallop = source.matches?(SCALLOP_MARKER)
          twitter = source.matches?(TWITTER_MARKER)
          Noir::ScalaSyntax.parse(content) do |root|
            scopes = {} of Int32 => String
            if scallop
              root.each("object_definition", "instance_expression") do |node|
                constructor = node.field("extend") || node
                next unless constructor.children.any? { |child| child.kind == "type_identifier" && child.text == "Subcommand" }
                name = constructor.field("arguments").try(&.children.first?).try(&.string_value) || next
                target = scopes[node.start] = "#{root_url}/#{name}"
                fetch_endpoint(endpoints, target, path, node.row + 1)
              end
            end

            root.each_call do |call|
              fn = call.function.text
              args = call.args
              name = args.first?.try(&.string_value)
              if scopt && fn.in?("cmd", "Command") && name
                target = "#{root_url}/#{name}"
                fetch_endpoint(endpoints, target, path, call.row + 1)
                chain = call.chain
                scopes[chain.start] = target if chain.name == "children"
                next
              end
              kind = case fn
                     when "opt"
                       next unless scopt || scallop
                       name ||= args[1]?.try(&.string_value) if scopt
                       name ||= call.binding if scallop
                       "flag"
                     when "trailArg"
                       next unless scallop
                       name ||= call.binding
                       "argument"
                     when "arg", "Opts.argument"
                       next unless scopt
                       "argument"
                     when "Opts.flag", "Opts.option"
                       next unless scopt
                       "flag"
                     when "flag"
                       next unless twitter
                       "flag"
                     when "sys.env", "sys.env.get"
                       next unless emit_env
                       "env"
                     else
                       next
                     end
              next unless name
              name = name.lchop('<').rchop('>') if kind == "argument"
              target = root_url
              unless kind == "env" || scopes.empty?
                parent = call.parent
                while enclosing = parent
                  if url = scopes[enclosing.start]?
                    target = url
                    break
                  end
                  parent = enclosing.parent
                end
              end
              fetch_endpoint(endpoints, target, path, call.row + 1).push_param(Param.new(name, "", kind))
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
      stem = File.basename(path, ".scala")
      if stem == "Main" || stem == "main" || stem == "Cli" || stem == "App"
        if name = cli_directory_binary_name(path)
          return name
        end
      end
      stem
    end
  end
end
