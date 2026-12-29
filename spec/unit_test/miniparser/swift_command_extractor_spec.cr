require "spec"
require "../../../src/miniparsers/swift_command_extractor"

private def swift_command_tree(source : String)
  Noir::SwiftCommandExtractor.new(Noir::SwiftSourceIndex.new(source), "tool")
end

describe Noir::SwiftCommandExtractor do
  it "requires a direct command conformance" do
    source = <<-SWIFT
      struct Box: Container<ParsableCommand> {}
      struct Other: Mock.ParsableCommand {}
      struct Tool: Sendable, ArgumentParser.AsyncParsableCommand {}
      SWIFT
    swift_command_tree(source).urls.values.should eq(["cli://tool"])
  end

  it "identifies package-visible entry points" do
    source = "struct Unused: ParsableCommand {}\n@main package struct Tool: ParsableCommand {}"
    swift_command_tree(source).urls.values.should eq(["cli://tool"])
  end

  it "accepts a typed configuration initializer only on the expected type" do
    source = <<-SWIFT
      struct Tool: ParsableCommand {
        static var configuration: CommandConfiguration = .init(commandName: "ops")
      }
      struct Run: ParsableCommand {
        static let configuration: Other = .init(commandName: "fake")
      }
      SWIFT
    swift_command_tree(source).urls.values.should eq(["cli://ops", "cli://ops/run"])
  end

  it "recognizes module-qualified explicit initializers" do
    source = %q(struct Tool: ParsableCommand { static let configuration = ArgumentParser.CommandConfiguration.init(commandName: "run") })
    swift_command_tree(source).urls.values.should eq(["cli://run"])
  end

  it "includes a static default subcommand without unrelated siblings" do
    source = <<-SWIFT
      @main struct Tool: ParsableCommand {
        static let configuration = CommandConfiguration(defaultSubcommand: List.self)
      }
      struct List: ParsableCommand {}
      struct Other: ParsableCommand {}
      SWIFT
    swift_command_tree(source).urls.values.should eq(["cli://tool", "cli://tool/list"])
  end

  it "selects a qualified child without importing its namesakes" do
    source = <<-SWIFT
      @main struct Tool: ParsableCommand {
        static let configuration = CommandConfiguration(subcommands: [Admin.List.self])
      }
      enum Admin { struct List: ParsableCommand {} }
      enum Other { struct List: ParsableCommand {} }
      SWIFT
    swift_command_tree(source).urls.values.should eq(["cli://tool", "cli://tool/list"])
  end

  it "prefers the lexical child over a global namesake" do
    source = <<-SWIFT
      @main struct Tool: ParsableCommand {
        static let configuration = CommandConfiguration(subcommands: [Run.self])
        struct Run: ParsableCommand { @Flag var local = false }
      }
      struct Run: ParsableCommand { @Flag var global = false }
      SWIFT
    names = [] of String
    swift_command_tree(source).each_option { |_, _, name, _| names << name }
    names.should eq(["local"])
  end

  it "resolves Self without falling back to a global child" do
    source = <<-SWIFT
      @main struct Tool: ParsableCommand {
        static let configuration = CommandConfiguration(subcommands: [Self.Run.self, Self.Other.self])
        struct Run: ParsableCommand {}
      }
      struct Other: ParsableCommand {}
      SWIFT
    swift_command_tree(source).urls.values.should eq(["cli://tool", "cli://tool/run"])
  end

  it "avoids choosing a qualified intermediate command as root" do
    source = <<-SWIFT
      enum Admin {
        struct Run: ParsableCommand {
          static let configuration = CommandConfiguration(subcommands: [List.self])
        }
        struct List: ParsableCommand {}
      }
      struct Tool: ParsableCommand {
        static let configuration = CommandConfiguration(subcommands: [Admin.Run.self])
      }
      SWIFT
    swift_command_tree(source).urls.values.should eq(["cli://tool", "cli://tool/run", "cli://tool/run/list"])
  end

  it "does not leak option groups across namespaces" do
    source = <<-SWIFT
      struct Tool: ParsableCommand { @OptionGroup var options: Admin.Shared }
      enum Admin { struct Shared: ParsableArguments { @Flag var quiet = false } }
      struct Shared: ParsableArguments { @Flag var other = false }
      SWIFT
    names = [] of String
    swift_command_tree(source).each_option { |_, _, name, _| names << name }
    names.should eq(["quiet"])
  end

  it "attributes runtime reads in extensions to registered commands only" do
    source = <<-SWIFT
      @main struct Tool: ParsableCommand {
        static let configuration = CommandConfiguration(subcommands: [Run.self])
      }
      struct Run: ParsableCommand {}
      struct Orphan: ParsableCommand {}
      extension Run { func run() { print(getenv("OPT")) } }
      extension Orphan { func run() { print(getenv("SKIP")) } }
      SWIFT
    reads = [] of Tuple(String, String)
    swift_command_tree(source).each_environment { |url, _, name, _| reads << {url, name} }
    reads.should eq([{"cli://tool/run", "OPT"}])
  end

  it "reads decimal argument positions with Swift separators" do
    source = "print(CommandLine.arguments[1_0], CommandLine.arguments[0_0], CommandLine.arguments[1 + 2])"
    names = [] of String
    swift_command_tree(source).each_subscript(false) { |_, _, name, _| names << name }
    names.should eq(["arg10"])
  end

  it "prefers explicitly qualified custom flag names" do
    source = %q(struct Tool: ParsableCommand { @Flag(name: ArgumentParser.NameSpecification.customLong("save")) var store = false })
    names = [] of String
    swift_command_tree(source).each_option { |_, _, name, _| names << name }
    names.should eq(["save"])
  end

  it "keeps option groups with same-file extensions available" do
    source = <<-SWIFT
      struct Tool: ParsableCommand { @OptionGroup var group: Shared }
      struct Shared: ParsableArguments { @Flag var verbose = false }
      extension Shared { func extra() {} }
      SWIFT
    names = [] of String
    swift_command_tree(source).each_option { |_, _, name, _| names << name }
    names.should eq(["verbose"])
  end

  it "tracks nested types declared in qualified extensions" do
    source = <<-SWIFT
      @main struct Tool: ParsableCommand {
        static let configuration = CommandConfiguration(subcommands: [Admin.Users.List.self])
      }
      enum Admin { enum Users {} }
      extension Admin.Users { struct List: ParsableCommand {} }
      SWIFT
    swift_command_tree(source).urls.values.should eq(["cli://tool", "cli://tool/list"])
  end

  it "retains fallback siblings for a dynamic list with a known default" do
    source = <<-SWIFT
      struct Tool: ParsableCommand {
        static let configuration = CommandConfiguration(subcommands: commands, defaultSubcommand: List.self)
      }
      struct List: ParsableCommand {}
      struct Other: ParsableCommand {}
      SWIFT
    swift_command_tree(source).urls.values.should eq(["cli://tool", "cli://tool/list", "cli://tool/other"])
  end
end
