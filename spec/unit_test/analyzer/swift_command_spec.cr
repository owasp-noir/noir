require "../../spec_helper"
require "../../../src/analyzer/analyzers/swift/cli"

private def swift_commands(source : String, path : String = "/repo/main.swift")
  locator = CodeLocator.instance
  locator.clear_all
  locator.register_file(path, source)
  Analyzer::Swift::Cli.new(create_test_options).analyze.to_h { |ep| {ep.url, ep.params.map(&.name)} }
ensure
  CodeLocator.instance.clear_all
end

describe "Swift command scope" do
  it "reads registered sources without requiring a physical file" do
    swift_commands("print(CommandLine.arguments[1])").should eq({"cli://main" => ["arg1"]})
  end

  it "uses a command's own configuration and decoded static name" do
    swift_commands(<<-SWIFT).keys.should eq(["cli://ops"])
      struct MyTool: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: #"ops"#)
        static let unused = CommandConfiguration(commandName: "wrong")
      }
      SWIFT
  end

  it "uses a kebab-case fallback when a name is dynamic" do
    swift_commands(<<-SWIFT).keys.should eq(["cli://http-tool"])
      struct HTTPTool: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: config.name)
      }
      SWIFT
  end

  it "keeps unregistered siblings and unrelated wrappers out of the command tree" do
    swift_commands(<<-SWIFT).should eq({"cli://ops" => ["verbose"], "cli://ops/run" => ["config"]})
      struct Ops: ParsableCommand {
        static let configuration = CommandConfiguration(subcommands: [Run.self])
        @Flag var verbose = false
      }
      struct Run: ParsableCommand { @Argument var config: String }
      struct Unused: ParsableCommand { @Flag var hidden = false }
      struct Model { @Option var extra: String }
      SWIFT
  end

  it "reconstructs nested registrations even with child declarations first" do
    swift_commands(<<-SWIFT).keys.sort!.should eq(["cli://ops", "cli://ops/user", "cli://ops/user/show"])
      struct User: ParsableCommand {
        static let configuration = CommandConfiguration(subcommands: [Show.self])
      }
      struct Show: AsyncParsableCommand {}
      struct Ops: ParsableCommand {
        static let configuration = CommandConfiguration(subcommands: [User.self])
      }
      SWIFT
  end

  it "keeps environment and argument reads on the command that uses them" do
    swift_commands(<<-SWIFT).should eq({"cli://ops" => ["ROOT"], "cli://ops/run" => ["TOKEN", "arg2"]})
      struct Ops: ParsableCommand {
        static let configuration = CommandConfiguration(subcommands: [Run.self])
        func run() { print(getenv("ROOT")) }
      }
      struct Run: ParsableCommand {
        func run() {
          print(ProcessInfo.processInfo.environment[
            #"TOKEN"#
          ])
          print(CommandLine.arguments[
            2
          ])
        }
      }
      SWIFT
  end

  it "rejects qualified receiver suffixes and reads real module-qualified accesses" do
    swift_commands(<<-SWIFT).should eq({"cli://main" => ["REAL", "ENV", "arg3"]})
      print(client.getenv("wrong"))
      print(client().getenv("wrong"))
      print(object.CommandLine.arguments[1])
      print(other.ProcessInfo.processInfo.environment["wrong"])
      print(Darwin.getenv("REAL"))
      print(Foundation.ProcessInfo.processInfo.environment["ENV"])
      print(Swift.CommandLine.arguments[3])
      SWIFT
  end

  it "prefers long names, falls back to explicit short names and ignores example calls" do
    swift_commands(<<-SWIFT).should eq({"cli://tool" => ["x", "output", "mode", "input"]})
      struct Tool: ParsableCommand {
        @Flag(name: .customShort("x")) var expanded = false
        @Option(name: [.customShort("o"), .customLong("output")]) var file: String
        @Option(help: example.customLong("fake")) var mode: String
        @Argument /* name */ var input: String
      }
      SWIFT
  end

  it "skips command wrappers from SwiftPM dependencies" do
    swift_commands("print(CommandLine.arguments[1])", "/repo/.build/checkouts/pkg/main.swift").should be_empty
  end

  it "does not truncate long conformance lists or match a nearby type" do
    padding = "SomeProtocol, " * 24
    swift_commands("struct Tool: #{padding}ParsableCommand {}\nstruct Other {}").keys.should eq(["cli://tool"])
  end

  it "terminates on a cyclic command registration" do
    swift_commands(<<-SWIFT).keys.should eq(["cli://first", "cli://first/second"])
      struct First: ParsableCommand {
        static let configuration = CommandConfiguration(subcommands: [Second.self])
      }
      struct Second: ParsableCommand {
        static let configuration = CommandConfiguration(subcommands: [First.self])
      }
      SWIFT
  end

  it "uses the default long name when it accompanies a custom short alias" do
    swift_commands(<<-SWIFT).should eq({"cli://tool" => ["dry-run", "v"]})
      struct Tool: ParsableCommand {
        @Flag(name: [.customShort("d"), .long]) var dryRun = false
        @Flag(name: .short) var verbose = false
      }
      SWIFT
  end

  it "keeps standalone CommandLine reads inside a main type" do
    swift_commands(<<-SWIFT).should eq({"cli://main" => ["arg1"]})
      @main struct Entry {
        static func main() { print(CommandLine.arguments[1]) }
      }
      SWIFT
  end

  it "attaches an option group only to commands that include it" do
    swift_commands(<<-SWIFT).should eq({"cli://tool" => [] of String, "cli://tool/export" => ["verbose"]})
      struct Tool: ParsableCommand {
        static let configuration = CommandConfiguration(subcommands: [Export.self])
      }
      struct Export: ParsableCommand { @OptionGroup var common: Shared }
      struct Shared: ParsableArguments { @Flag var verbose = false }
      struct Orphan: ParsableArguments { @Flag var other = false }
      SWIFT
  end

  it "does not invent subcommands for a standalone main command" do
    swift_commands(<<-SWIFT).keys.should eq(["cli://main-tool"])
      struct Unused: ParsableCommand {}
      @main struct MainTool: ParsableCommand { @Flag var verbose = false }
      SWIFT
  end

  it "terminates on nested cyclic option groups and shares flags across owners" do
    swift_commands(<<-SWIFT).should eq({"cli://tool" => ["count"], "cli://tool/list" => ["count"]})
      struct Tool: ParsableCommand {
        static let configuration = CommandConfiguration(subcommands: [List.self])
        @OptionGroup var outer: Outer
      }
      struct List: ParsableCommand { @OptionGroup var inner: Inner }
      struct Outer: ParsableArguments { @OptionGroup var inner: Inner }
      struct Inner: ParsableArguments { @OptionGroup var outer: Outer; @Option var count: Int }
      SWIFT
  end
end
