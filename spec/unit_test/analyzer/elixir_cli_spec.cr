require "../../spec_helper"
require "../../../src/analyzer/analyzers/elixir/cli"

private def elixir_cli_inputs(source : String) : Array(String)
  locator = CodeLocator.instance
  locator.clear_all
  locator.register_file("/repo/worker.exs", source)
  Analyzer::Elixir::Cli.new(create_test_options).analyze.flat_map do |endpoint|
    endpoint.params.map { |param| "#{param.name}:#{param.param_type}" }
  end.sort!
ensure
  CodeLocator.instance.clear_all
end

describe Analyzer::Elixir::Cli do
  it "reads only OptionParser declarations and uses long option spelling" do
    elixir_cli_inputs(<<-EX).should eq(["dry-run:flag", "path:flag", "verbose:flag"])
      OptionParser.parse_head!(argv, strict: [dry_run: :boolean, path: [:string, :keep]], aliases: [p: :path])
      argv |> OptionParser.next([switches: [verbose: :count]])
      Other.parse(argv, switches: [wrong: :boolean])
      OptionParser.parse(argv, extra, switches: [invalid: :boolean])
      EX
  end

  it "reads literal keyword entries and ignores computed keys" do
    elixir_cli_inputs(<<-'EX').should eq(["color:flag", "log-level:flag"])
      Elixir.OptionParser.parse!(argv, [
        # switches: [comment: :string]
        strict: [{:color, :boolean}, "log_level": :string, "#{dynamic}": :string]
      ])
      EX
  end

  it "skips quoted calls and their nested modules even in a CLI" do
    elixir_cli_inputs(<<-EX).should eq(["REAL:env"])
      System.argv()
      quote do
        defmodule Example do
          OptionParser.parse(argv, switches: [example: :string])
          System.get_env("EXAMPLE")
        end
      end
      quote do: System.get_env("DOC")
      System.fetch_env!("REAL")
      EX
  end

  it "keeps evaluated quote options but skips their quoted bodies" do
    elixir_cli_inputs(<<-EX).should eq(["MODE:env"])
      System.argv()
      quote bind_quoted: [mode: System.get_env("MODE"), example: quote(do: System.get_env("NESTED"))] do
        System.get_env("DOC")
      end
      EX
  end

  it "scopes CLI and web evidence to the module that owns each read" do
    elixir_cli_inputs(<<-EX).should eq(["MODE:env", "quiet:flag"])
      defmodule Command do
        System.get_env("MODE", "short")
        OptionParser.parse_head(argv, strict: [quiet: :boolean])
      end
      defmodule Web do
        System.argv()
        System.get_env("WEB")
        import Plug.Conn
      end
      defmodule Config do
        System.get_env("OTHER")
      end
      EX
  end

  it "rejects argv setters and examples as CLI evidence" do
    elixir_cli_inputs(<<-EX).should be_empty
      System.argv(["example"])
      quote do: System.argv()
      System.get_env("OTHER")
      EX
  end
end

describe "Elixir CLI option declarations" do
  it "resolves an attribute where the parser uses it and keeps the original snapshot" do
    elixir_cli_inputs(<<-EX).should eq(["color:flag", "dry-run:flag", "verbose:flag"])
      defmodule Cmd do
        @flags [dry_run: :boolean, color: :boolean]
        @opts [strict: @flags, aliases: [c: :color]]
        @flags [verbose: :boolean]
        def run(argv), do: argv |> OptionParser.parse_head!(@opts)
        def other(argv), do: OptionParser.next(argv, switches: @flags)
      end
      EX
  end

  it "recognizes keyword, tuple and complete options lists but skips unused attributes" do
    elixir_cli_inputs(<<-EX).should eq(["file:flag", "level:flag", "watch:flag"])
      defmodule Cmd do
        @unused [other: :boolean]
        @opts [switches: [file: [:string, :keep]], aliases: [f: :file]]
        @flags level: :integer
        @copy @flags
        @flags [{:watch, :boolean}]
        def run(args) do
          OptionParser.parse(args, @opts)
          OptionParser.parse!(args, strict: @copy)
          args |> OptionParser.parse_head([strict: @flags])
        end
      end
      EX
  end

  it "does not borrow attributes from another module, a quote, a later write or the argv position" do
    elixir_cli_inputs(<<-EX).should eq(["outer:flag"])
      defmodule Parent do
        @flags [outer: :boolean]
        defmodule Child do
          def run(args), do: OptionParser.parse(args, strict: @flags)
          @flags [inner: :boolean]
        end
        def run(args), do: OptionParser.parse(args, strict: @flags)
      end
      defmodule Other do
        @opts [strict: [wrong: :string]]
        quote do: @flags [quoted: :boolean]
        def run(args) do
          OptionParser.parse(@opts, aliases: [w: :wrong])
          OptionParser.parse(args, strict: @flags)
        end
        @flags [late: :boolean]
      end
      EX
  end

  it "invalidates a reassigned dynamic attribute" do
    elixir_cli_inputs(<<-EX).should be_empty
      defmodule Cmd do
        @flags [stale: :string]
        @flags build_flags()
        def run(args), do: OptionParser.parse(args, strict: @flags)
      end
      EX
  end

  it "follows the first option and omits keys that cannot be long flags" do
    elixir_cli_inputs(<<-EX).should eq(["first:flag", "out-dir:flag"])
      OptionParser.parse(args,
        strict: [first: :string, out_dir: :string, "dry-run": :boolean, "x=y": :string, "": :integer],
        strict: [last: :string])
      EX
  end

  it "deduplicates by both name and input kind across files for one command" do
    locator = CodeLocator.instance
    locator.clear_all
    locator.register_file("/repo/worker.ex", <<-EX)
      System.get_env("format")
      OptionParser.parse(args, switches: [format: :string])
      EX
    locator.register_file("/repo/worker.exs", <<-EX)
      OptionParser.parse!(args, strict: [format: :string, verbose: :boolean])
      System.get_env("format")
      EX
    result = Analyzer::Elixir::Cli.new(create_test_options).analyze
    result.size.should eq(1)
    result.first.params.map { |p| "#{p.name}:#{p.param_type}" }.sort!.should eq(["format:env", "format:flag", "verbose:flag"])
    result.first.details.code_paths.map(&.path).sort!.should eq(["/repo/worker.ex", "/repo/worker.exs"])
  ensure
    CodeLocator.instance.clear_all
  end
end
