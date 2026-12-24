require "./ruby_source_index"

module Noir::RubyCliExtractor
  extend self

  alias Call = RubySourceIndex::Call
  alias Argument = RubySourceIndex::Argument
  record Input, command : String, line : Int32, name : String = "", type : String = ""
  record Program, name : String?, inputs : Array(Input)

  EVIDENCE      = Regex.union("Thor", "OptionParser", "GLI::App", "TTY::Option", "Commander::Methods", "Slop", "ARGV", "Optimist", "Clamp::Command", "Dry::CLI::Command")
  WEB_LIBRARIES = %w[sinatra rails action_controller active_record grape hanami roda rack rackup puma unicorn thin]
  ARGV_READS    = %w[shift pop first last fetch]
  SLOP_OPTIONS  = %w[string integer int float bool boolean array symbol null on]

  def extract(source : String) : Program?
    return unless source.matches?(EVIDENCE)
    index = RubySourceIndex.parse(source)
    argv = index.calls.any? { |call| call.receiver == "ARGV" && ARGV_READS.includes?(call.name) } || index.reads.any?(&.receiver.==("ARGV"))
    cli = index.types.any? { |type| type.superclass.in?("Thor", "Thor::Group", "Clamp::Command", "Dry::CLI::Command") } ||
          index.constants.any?(&.in?("GLI::App", "TTY::Option", "Commander::Methods")) ||
          index.calls.any? do |call|
            (call.name == "new" && call.receiver == "OptionParser") ||
              (call.name == "options" && call.receiver == "Optimist") ||
              (call.receiver == "Slop" && call.name.in?("new", "parse"))
          end
    return unless cli || argv

    inputs = [] of Input
    emit_env = !web?(index)
    calls = index.calls.group_by(&.scope)
    index.types.each do |type|
      declarations = calls[type.scope]? || [] of Call
      case type.superclass
      when "Thor"
        thor_commands(type, declarations, inputs)
      when "Thor::Group"
        next unless index.calls.any? { |call| call.name == "start" && call.receiver.split("::").last == type.name.split("::").last }
        inputs << Input.new("", type.line)
        declared_options(declarations, "", "class_option", inputs)
      when "Dry::CLI::Command"
        command = type.name.split("::").last.downcase
        inputs << Input.new(command, type.line)
        declared_options(declarations, command, "option", inputs)
      end
    end

    index.calls.each do |call|
      if call.receiver == "ARGV" && ARGV_READS.includes?(call.name)
        positional(call.name == "fetch" ? call.arguments.first? : nil, call.line, inputs)
      elsif call.receiver == "ENV" && call.name == "fetch"
        add_env(call.arguments.first?, call.line, inputs) if emit_env
      elsif cli && !call.in_method
        collect_options(index, call, inputs)
      end
    end
    index.reads.each do |read|
      case read.receiver
      when "ARGV" then positional(read.arguments.first?, read.line, inputs)
      when "ENV"  then add_env(read.arguments.first?, read.line, inputs) if emit_env
      end
    end
    Program.new(program_name(index), inputs.sort_by!(&.line))
  end

  private def web?(index : RubySourceIndex) : Bool
    index.types.any?(&.superclass.in?("Sinatra::Base", "Grape::API", "ApplicationController")) ||
      index.calls.any? do |call|
        (call.receiver == "Rails" && call.name == "application") ||
          (call.name == "require" && WEB_LIBRARIES.includes?(call.arguments.first?.try(&.value).to_s.split('/').first))
      end
  end

  private def program_name(index : RubySourceIndex) : String?
    index.calls.each do |call|
      next unless call.name == "program" && call.arguments.first?.try(&.value) == "name"
      return call.arguments[1]?.try(&.value)
    end
    index.assignments.each do |lhs, rhs|
      next unless lhs == "banner" || lhs.ends_with?(".banner")
      if value = rhs.value
        return value.lchop("Usage:").strip.split.first? if value.starts_with?("Usage:")
      end
    end
    nil
  end

  private def thor_commands(type : RubySourceIndex::Type, calls : Array(Call), inputs : Array(Input))
    declarations = calls.reject(&.in_method).select { |call| call.receiver.empty? && call.ancestors.empty? }
    cursor = 0
    type.methods.each do |method|
      preceding = declarations[cursor..].take_while { |call| call.start_byte < method.start_byte }.to_a
      cursor += preceding.size
      next unless method.visibility == "public" && method.name != "initialize"
      desc = preceding.reverse_each.find { |call| call.name == "desc" }
      command = desc.try(&.arguments.first?).try(&.value).try(&.split.first?) || method.name
      inputs << Input.new(command, method.line)
      preceding.each do |call|
        next unless call.name.in?("method_option", "option")
        name = call.arguments.first?.try(&.value) || next
        inputs << Input.new(command, method.line, name, "flag")
      end
    end
  end

  private def declared_options(calls : Array(Call), command : String, option : String, inputs : Array(Input))
    calls.each do |call|
      next if call.in_method || !call.receiver.empty?
      next unless call.name.in?(option, "argument")
      name = call.arguments.first?.try(&.value) || next
      inputs << Input.new(command, call.line, name, call.name == option ? "flag" : "argument")
    end
  end

  private def collect_options(index : RubySourceIndex, call : Call, inputs : Array(Input))
    parents = call.ancestors.map { |id| index.calls[id] }
    first = call.arguments.first? || return
    value = first.value
    scope = call.scope.try { |id| index.scopes[id].superclass.lchop("::") }
    if scope == "Clamp::Command"
      parts = parents.select(&.name.==("subcommand")).compact_map(&.arguments.first?.try(&.value))
      case call.name
      when "subcommand"
        inputs << Input.new((parts << value).join('/'), call.line) if value
      when "option"
        switch(first.values).try { |name| inputs << Input.new(parts.join('/'), call.line, name, "flag") }
      when "parameter"
        value.try(&.lchop('[').split.first?).try { |name| inputs << Input.new(parts.join('/'), call.line, name.rstrip(']').downcase, "argument") }
      end
      return
    end

    commands = parents.select(&.name.==("command"))
    path = commands.compact_map(&.arguments.first?.try(&.value))
    if call.name == "command" && value
      inputs << Input.new((path << value).join('/'), call.line)
    elsif call.name.in?("flag", "switch") && value
      inputs << Input.new(path.join('/'), call.line, value, "flag")
    elsif call.name == "option" && commands.any?(&.parameters.includes?(call.receiver))
      switch(call.arguments.flat_map(&.values)).try { |name| inputs << Input.new(path.join('/'), call.line, name, "flag") }
    elsif call.name == "opt" && value && parents.any? { |parent| parent.receiver == "Optimist" && parent.name == "options" }
      inputs << Input.new("", call.line, value, "flag")
    elsif call.receiver.empty? && index.constants.includes?("TTY::Option") && call.name.in?("option", "keyword", "argument") && value
      inputs << Input.new("", call.line, value, call.name == "argument" ? "argument" : "flag")
    elsif (call.name == "on" && !call.receiver.empty?) ||
          (SLOP_OPTIONS.includes?(call.name) && parents.any? { |parent| parent.receiver == "Slop" && parent.parameters.includes?(call.receiver) })
      switch(call.arguments.flat_map(&.values)).try { |name| inputs << Input.new("", call.line, name, "flag") }
    end
  end

  private def switch(values : Array(String)) : String?
    names = values.compact_map { |value| value[/\A(--?[A-Za-z0-9][\w-]*)/, 1]? }
    (names.find(&.starts_with?("--")) || names.first?).try(&.lstrip('-'))
  end

  private def positional(arg : Argument?, line : Int32, inputs : Array(Input))
    name = arg ? (arg.kind == "integer" ? "arg#{arg.text}" : "arg") : "arg0"
    inputs << Input.new("", line, name, "argument")
  end

  private def add_env(arg : Argument?, line : Int32, inputs : Array(Input))
    arg.try(&.value).try { |name| inputs << Input.new("", line, name, "env") }
  end
end
