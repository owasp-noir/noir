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
