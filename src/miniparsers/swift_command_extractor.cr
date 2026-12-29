require "./swift_source_index"

module Noir
  # Resolve command registrations inside one source file. Key commands by
  # their declaration scope so nested functions inherit the correct owner.
  class SwiftCommandExtractor
    alias Call = SwiftSourceIndex::Call
    record Command, name : String, children : Array(String)?

    COMMAND = /(@main\s+(?:(?:public|private|internal|fileprivate|package|final)\s+)*)?\b(?:struct|enum|class)\s+(\w+)\s*:\s*(?:[\w.]+\s*,\s*)*(?:ArgumentParser\s*\.\s*)?(?:Async)?ParsableCommand\b[^{};]*\{/

    getter urls = {} of Int32 => String
    @root : String
    @commands = {} of Int32 => Command
    @extensions = {} of Int32 => Int32

    def initialize(@index : SwiftSourceIndex, fallback : String)
      @root = "cli://#{fallback}"
      configs = {} of Int32 => Call
      @index.calls.each do |call|
        next if call.declaration? || call.assignment != "configuration"
        direct = call.name == "CommandConfiguration" && call.receiver.in?("", "ArgumentParser")
        inferred = call.name == "init" && call.receiver == "." &&
                   call.assignment_type.in?("CommandConfiguration", "ArgumentParser.CommandConfiguration")
        explicit_init = call.name == "init" && call.receiver.in?("CommandConfiguration", "ArgumentParser.CommandConfiguration")
        next unless direct || inferred || explicit_init
        if scope = call.scope
          configs[scope] = call
        end
      end
      entry = nil
      @index.lexer.scan_syntax(COMMAND) do |match, _, finish|
        open = finish - 1
        next unless @index.types.has_key?(open)
        entry = open if match[1]?
        type = match[2]
        config = configs[open]?
        explicit = config.try(&.argument("commandName")).try { |text| SwiftSourceIndex.string_literal(text) }
        name = explicit.try(&.presence) || kebab(type)
        list = config.try(&.argument("subcommands"))
        children = list.try { |text| subcommands(text) }
        if (!list || children || match[1]?) && (default = config.try(&.argument("defaultSubcommand")))
          if child = command_type(default)
            (children ||= [] of String) << child
          end
        end
        @commands[open] = Command.new(name, children)
      end
      build_urls(entry)
    end

    private def command_type(text : String) : String?
      text.match(/\A(\w+(?:\s*\.\s*\w+)*)\s*\.\s*self\z/).try(&.[1].gsub(/\s+/, ""))
    end

    # An unresolved list cannot prove that a sibling is unregistered.
    private def subcommands(text : String) : Array(String)?
      return unless text.starts_with?('[') && text.ends_with?(']')
      names = [] of String
      SwiftSourceIndex.arguments(text[1...-1]).each do |item|
        names << (command_type(item.text) || return)
      end
      names
    end

    private def type_path(open : Int32) : String
      name = @index.types[open]
      scope = @index.parents[open]?
      while scope
        if parent = @index.extensions[scope]? || @index.types[scope]?
          name = "#{parent}.#{name}"
        end
        scope = @index.parents[scope]?
      end
      name
    end

    # A nested type wins over an equally named sibling or global.
    private def resolve(types : Hash(String, Array(Int32)), owner : Int32, name : String) : Int32?
      prefix = type_path(owner)
      if name.starts_with?("Self.")
        matches = types["#{prefix}.#{name.lchop("Self.")}"]? || return
        return matches.first if matches.size == 1
        return
      end
      loop do
        if matches = types["#{prefix}.#{name}"]?
          return matches.size == 1 ? matches.first : nil
        end
        break unless dot = prefix.rindex('.')
        prefix = prefix[0...dot]
      end
      matches = types[name]? || return
      matches.first if matches.size == 1
    end

    private def build_urls(entry : Int32?)
      return if @commands.empty?
      by_type = @commands.keys.group_by { |open| type_path(open) }
      @index.extensions.each do |open, type|
        matches = by_type[type]? || next
        @extensions[open] = matches.first if matches.size == 1
      end
      children = {} of Int32 => Array(Int32)
      registered = Set(Int32).new
      @commands.each do |open, cmd|
        next unless names = cmd.children
        children[open] = names.compact_map { |name| resolve(by_type, open, name) }
        registered.concat(children[open])
      end
      root = entry || children.each_key.find { |open| !registered.includes?(open) } || @commands.first[0]
      @root = "cli://#{@commands[root].name}"
      @urls[root] = @root
      if @commands[root].children.nil?
        return if entry
        @commands.each do |open, cmd|
          @urls[open] = "#{@root}/#{cmd.name}" unless open == root
        end
        return
      end

      pending = [root]
      while parent = pending.shift?
        children[parent]?.try &.each do |open|
          next if @urls.has_key?(open)
          @urls[open] = "#{@urls[parent]}/#{@commands[open].name}"
          pending << open
        end
      end
    end

    # A property belongs to its immediate command. A runtime read can
    # occur several closure scopes inside the command.
    private def owner(scope : Int32?) : String?
      return @root if @commands.empty?
      while scope
        return @urls[@extensions[scope]? || scope]? if @index.types.has_key?(scope)
        scope = @index.parents[scope]?
      end
      @root
    end

    private def each_property(&) : Nil
      properties = @index.properties
      if @commands.empty?
        properties.each { |property| yield @root, property }
        return
      end

      by_scope = properties.group_by(&.scope)
      groups = if properties.any?(&.wrapper.==("OptionGroup"))
                 @index.types.keys.reject { |open| @index.extensions.has_key?(open) }.group_by { |open| type_path(open) }
               end
      @urls.each do |open, url|
        pending = [open]
        seen = Set{open}
        while owner = pending.shift?
          by_scope[owner]?.try &.each do |property|
            if property.wrapper == "OptionGroup"
              type = property.type || next
              next unless groups
              scope = resolve(groups, owner, type) || next
              pending << scope if seen.add?(scope)
            else
              yield url, property
            end
          end
        end
      end
    end

    def each_option(&) : Nil
      each_property do |url, property|
        next unless property.wrapper.in?("Option", "Flag", "Argument")
        kind = property.wrapper == "Argument" ? "argument" : "flag"
        name = option_name(property) || kebab(property.name)
        yield url, property.row, name, kind
      end
    end

    private def option_name(property : SwiftSourceIndex::Property) : String?
      return if property.arguments.empty? || property.wrapper == "Argument"
      return unless property.arguments.includes?("name")
      spec = SwiftSourceIndex.arguments(property.arguments).find { |arg| arg.label == "name" }.try(&.text) || return
      names = if spec.starts_with?('[') && spec.ends_with?(']')
                SwiftSourceIndex.arguments(spec[1...-1]).map(&.text)
              else
                [spec]
              end
      short = nil
      names.each do |item|
        item = item.sub(/\A(?:ArgumentParser\.)?NameSpecification(?=\.)/, "") unless item.starts_with?('.')
        return if item.in?(".long", ".shortAndLong")
        if item == ".short"
          short = property.name[0].downcase.to_s
        elsif match = item.match(/\A\.custom(Long|Short)\s*\((.*)\)\z/m)
          name = SwiftSourceIndex.arguments(match[2]).first?.try(&.literal) || next
          return name if match[1] == "Long"
          short = name if name.size == 1
        end
      end
      short
    end

    def each_environment(&) : Nil
      @index.calls.each do |call|
        next if call.name != "getenv" || call.declaration? || call.previous
        next unless call.receiver.in?("", "Darwin", "Glibc", "Musl")
        next unless call.args.size == 1 && call.args.first.label.nil?
        name = call.args.first.literal || next
        url = owner(call.scope) || next
        yield url, call.row, name, "env"
      end
    end

    ENVIRONMENT = /(?<![\w.$])(?:Foundation\s*\.\s*)?ProcessInfo(?:\s*\.\s*processInfo|\s*\(\s*\))?\s*\.\s*environment\s*\[/

    ARGUMENTS = /(?<![\w.$])(?:Swift\s*\.\s*)?CommandLine\s*\.\s*arguments\s*\[\s*(\d[\d_]*)\s*\]/

    def each_subscript(emit_env : Bool, &) : Nil
      if emit_env
        @index.lexer.scan_syntax(ENVIRONMENT) do |_, start, finish|
          next if @index.qualified_at?(start)
          key = @index.subscript_text(finish - 1).try { |text| SwiftSourceIndex.string_literal(text) } || next
          url = owner(@index.scope_at(start)) || next
          yield url, @index.row(start), key, "env"
        end
      end
      @index.lexer.scan_syntax(ARGUMENTS) do |match, start, _|
        next if @index.qualified_at?(start)
        position = match[1].to_i?(underscore: true) || next
        next if position == 0
        url = owner(@index.scope_at(start)) || next
        yield url, @index.row(start), "arg#{position}", "argument"
      end
    end

    private def kebab(name : String) : String
      name.gsub(/([a-z0-9])([A-Z])/, "\\1-\\2").gsub(/([A-Z]+)([A-Z][a-z])/, "\\1-\\2").downcase
    end
  end
end
