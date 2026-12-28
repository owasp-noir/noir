require "./ruby_string_expression"

module Noir
  # What Ruby constants are worth, across files. A conditional, changed or
  # conflicting definition has no value. Reading is safe from several fibers.
  class RubyConstantTable
    alias TS = TreeSitter
    alias Node = LibTreeSitter::TSNode
    alias View = Proc(String, Int32?, Value)

    NAME       = /\A(?:::)?[A-Z]\w*(?:::[A-Z]\w*)*\z/
    MUTATORS   = "push|append|concat|prepend|unshift|shift|pop|insert|replace|clear|fill|keep_if|delete|delete_at|delete_if|\\w+!"
    MAX_ITEMS  =   50
    MAX_LENGTH = 1024
    MAX_STEPS  = 1000 # per evaluation; ends cyclic and doubling definitions

    # `text` has placeholders unless `certain`. `name`: the constant read, `items`: a list's value, `string`: whether a view sees a string in what has no value.
    record Value, text : String, certain : Bool, name : String? = nil, items : Array(String)? = nil, null : Bool = false, string : Bool = false
    record Definition, source : String?, nesting : Array(String), path : String, code : String = "0" # `code`: what it is if it runs

    @definitions = Hash(String, Array(Definition)).new { |hash, key| hash[key] = [] of Definition }
    @ancestors = Hash(String, Array(Definition)).new { |hash, key| hash[key] = [] of Definition } # `source` names one
    # By last name: {what changes, nesting, the variable or constant it changes through}
    @changes = Hash(String, Array({String, Array(String), String?})).new { |hash, key| hash[key] = [] of {String, Array(String), String?} }
    @files = Set(String).new
    # What each constant or variable changes through, by full name: `@changes`
    # resolved once, on the first read after the last `add`.
    @changed_through : Hash(String, Set(String?))?
    @lock = Mutex.new

    def add(path : String, source : String, index : RubySourceIndex) : Nil
      return unless @files.add?(path)
      @changed_through = nil
      index.scopes.each { |scope| @ancestors[scope.name].concat(scope.superclass.scan(NAME).map { |name| Definition.new(name[0], scope.nesting[1..], path) }) }
      # The last module included is searched first, a superclass after them all.
      index.calls.each do |call|
        scope = call.scope.try { |id| index.scopes[id] } if call.name.in?("include", "prepend") && call.receiver.empty? && call.ancestors.empty? && !call.in_method
        call.arguments.reverse_each { |arg| @ancestors[scope.name].unshift(Definition.new(arg.text, scope.nesting, path)) if arg.text.matches?(NAME) } if scope
      end
      TS.parse_ruby(source) { |root| collect(root, source, path, [] of String, true) }
    end

    # Matches where one of `names` is set or changed in place.
    def self.change_pattern(names : Enumerable(String)) : Regex
      /\b(?:#{names.join('|')})\b(?:\[[^\]\n]*\]|\.\w+)*\s*(?:(?:\|\||&&|\+)?=(?![=~>])|,[^\n=]*=(?![=~>])|<<|\.(?:#{MUTATORS})(?!\w))/
    end

    # Matches a file that may define, change, share or open any of `names`.
    def self.search_pattern(names : Enumerable(String)) : Regex
      any = names.map(&.rchop("::"))
      opened = names.map { |name| name.ends_with?("::") ? "#{name.rchop("::")}\\s*<" : "#{name}\\b(?!::)" }
      /#{change_pattern(any)}|=[ \t]*(?:(?:::)?\w+::)*(?:#{any.join('|')})\b(?!::)|\b(?:#{any.join('|')})\.[^\n]*(?:\{|\bdo)\s*\||\b(?:class|module)[ \t]+(?:\w+::)*(?:#{opened.join('|')})/
    end

    # Constants read in `source`, by last name. `Paths::` is the owner of one.
    def self.search_names(source : String) : Array(String)
      code = source.gsub(/'[^'\n]*'|(?:\A"|\})[^"#]*|%[wiWI].[^\])}>|]*/, " ")
      code.scan(/((?:[A-Z]\w*::)*)([A-Z]\w*)/).flat_map { |found| found[1].scan(/\w+::\z/).map(&.[0]) << found[2] }
    end

    # Names that what is known of `names` leans on: definitions and ancestors,
    # but for the `framework`'s own.
    def dependencies(names : Set(String), framework : String = "Grape") : Set(String)
      {@definitions, @ancestors}.flat_map do |known|
        known.select { |key, _| names.includes?(key.split("::").last) || names.includes?("#{key.split("::").last}::") }.values.flatten.map(&.source.to_s)
      end.reject(&.lchop("::").starts_with?("#{framework}::")).flat_map { |source| RubyConstantTable.search_names(source) }.to_set
    end

    def evaluate(source : String, nesting : Array(String), path : String, steps = [0]) : Value
      TS.parse_ruby(source) { |root| return evaluate(root, source, nesting, path, steps) }
    end

    private def evaluate(node : Node, source : String, nesting : Array(String), path : String, steps : Array(Int32)) : Value
      text = TS.node_text(node, source)
      unknown = Value.new("\#{#{text}}", false)
      return unknown if (steps[0] += 1) > MAX_STEPS
      literal = RubySourceIndex.literal(node, source)
      return Value.new(literal, true) if literal
      case TS.node_type(node)
      when "nil"            then Value.new("", true, null: true)
      when "string_content" then Value.new(text, true)
      when "constant", "scope_resolution"
        lookup(text, nesting, path, steps) || Value.new("{#{text.split("::").last}}", false, text.split("::").last)
      when "program", "parenthesized_statements", "interpolation"
        RubySourceIndex.wrapped_expression(node).try { |inner| evaluate(inner, source, nesting, path, steps) } || unknown
      when "string", "delimited_symbol", "chained_string", "binary"
        return unknown unless EntryPointSyntax.field_text(node, "operator", source).in?("", "+")
        values = parts(node, source, nesting, path, steps)
        joined = values.join(&.text)
        Value.new(joined, joined.bytesize <= MAX_LENGTH && values.all?(&.certain), values.compact_map(&.name).last?)
      when "array", "string_array", "symbol_array"
        values = parts(node, source, nesting, path, steps)
        values.size <= MAX_ITEMS && values.all?(&.certain) ? unknown.copy_with(items: values.map(&.text)) : unknown
      when "call", "element_reference"
        receiver = TS.field(node, "receiver") || TS.field(node, "object") || return unknown
        value = evaluate(receiver, source, nesting, path, steps)
        return value if !TS.field(node, "arguments") && !TS.field(node, "block") && EntryPointSyntax.field_text(node, "method", source).in?("freeze", "to_s", "to_sym")
        value.name ? Value.new("{#{value.name}}", false, value.name) : unknown
      else unknown
      end
    end

    private def parts(node : Node, source : String, nesting : Array(String), path : String, steps : Array(Int32)) : Array(Value)
      values = [] of Value
      TS.each_named_arg(node) { |child| values << evaluate(child, source, nesting, path, steps) }
      values
    end

    private def lookup(reference : String, nesting : Array(String), path : String, steps : Array(Int32)) : Value?
      return unless reference.matches?(NAME) && (key = locate(reference, nesting))
      definitions = (@definitions[key]? unless changed?(key)) || return
      steps[0] += 15 # bounds how deep definitions nest
      files = definitions.map(&.path)
      if files.includes?(path)
        definitions = definitions.select(&.path.==(path))
      else
        # What may be another app's cannot outrank what a third file defines.
        others = nesting.map_with_index { |_, depth| locate(reference, nesting[depth + 1..]) } << nesting.first?.try { |scope| inherited(scope, reference, Set(String).new) }
        return if others.any? { |other| other && @definitions[other]?.try(&.any? { |found| !files.includes?(found.path) }) }
      end
      values = definitions.map { |known| evaluate(known.source || return, known.nesting, known.path, steps).copy_with(name: key.split("::").last) }.uniq!
      value = values.first
      value.items ? value.copy_with(text: "{#{value.name}}") : value if values.size == 1 && (value.certain || value.items)
    end

    # Tells the constants that hold a string, as seen from `nesting`: one of the
    # definitions it may have does, with a value or not.
    private def strings(nesting : Array(String), path : String, steps = [0]) : Proc(String, Bool)
      ->(name : String) do
        keys = (0..nesting.size).compact_map { |depth| locate(name, nesting[depth..]) }.uniq!
        definitions = keys.flat_map { |key| @definitions[key]? || [] of Definition }
        own = definitions.select { |known| known.path == path && @definitions[keys.first]?.try(&.includes?(known)) }
        definitions = own unless own.empty?
        (steps[0] += 1) <= 100 && definitions.any? { |known| RubyStringExpression.string?(known.code, strings(known.nesting, known.path, steps)) }
      end
    end

    private def changed?(key : String, seen = Set(String).new) : Bool
      return false unless seen.add?(key)
      !!changed_through[key]?.try(&.any? { |other| !other || changed?(other, seen) })
    end

    private def changed_through : Hash(String, Set(String?))
      @lock.synchronize do
        @changed_through ||= begin
          found = Hash(String, Set(String?)).new
          @changes.each_value do |changes|
            changes.uniq.each do |target, from, other|
              locate(target, from).try { |key| (found[key] ||= Set(String?).new) << other }
            end
          end
          found
        end
      end
    end

    private def collect(node : Node, source : String, path : String, nesting : Array(String), certain : Bool) : Nil
      case kind = TS.node_type(node)
      when "class", "module"
        name = EntryPointSyntax.field_text(node, "name", source)
        nesting = [name.starts_with?("::") || nesting.empty? ? name.lchop("::") : "#{nesting.first}::#{name}"] + nesting
      when "assignment", "operator_assignment"
        TS.field(node, "left").try { |left| define(left, TS.field(node, "right"), source, path, nesting, certain && kind == "assignment") }
      when "method", "singleton_method"
        RubyParameterBindings.names(TS.field(node, "parameters"), source).each { |name| @changes["#{EntryPointSyntax.field_text(node, "name", source)}()"] << {"#{EntryPointSyntax.field_text(node, "name", source)}()", [] of String, "#{path} #{name}"} }
      when "binary", "call"
        target, change = kind == "call" ? {"receiver", "method"} : {"left", "operator"}
        target = TS.field(node, target)
        change(target, source, path, nesting) if EntryPointSyntax.field_text(node, change, source).matches?(/\A(?:<<|#{MUTATORS})\z/)
        # A method or a block is handed the object, or what is in it.
        EntryPointSyntax.arguments(node).each { |arg| change(arg, source, path, nesting, "#{EntryPointSyntax.field_text(node, "method", source)}()") }
        block = TS.field(node, "block").try { |part| TS.field(part, "parameters") }
        RubyParameterBindings.names(block, source).first?.try { |name| change(target, source, path, nesting, "#{path} #{name}") }
      end
      # Anywhere but directly in a class or file body, it may not run.
      certain &&= kind.in?("program", "class", "module", "body_statement")
      TS.each_named_child(node) { |child| collect(child, source, path, nesting, certain) }
    end

    # Notes that what `node` starts from, as `LIST` in `LIST[0].strip`, is
    # changed in place, or is changed when `through`, which may share it, is.
    private def change(node : Node?, source : String, path : String, nesting : Array(String), through : String? = nil) : Nil
      while node
        name = TS.node_text(node, source).presence.try(&.[/\A[\w:@$]+\z/]?)
        return if EntryPointSyntax.field_text(node, "method", source).in?("dup", "clone")
        node = TS.field(node, "receiver") || TS.field(node, "object") || (RubySourceIndex.wrapped_expression(node) if TS.node_type(node) == "parenthesized_statements")
      end
      return unless name
      name = "#{path} #{name}" unless name.matches?(NAME) # a variable, told apart by file only
      @changes[name.split("::").last] << {name, nesting, through}
    end

    private def define(left : Node, right : Node?, source : String, path : String, nesting : Array(String), certain : Bool) : Nil
      return TS.each_named_child(left) { |target| define(target, nil, source, path, nesting, false) } if TS.node_type(left) == "left_assignment_list"
      return change(left, source, path, nesting) if TS.node_type(left) == "element_reference"
      name = TS.node_text(left, source).lchop("::")
      return change(right, source, path, nesting, "#{path} #{name}") unless name.matches?(NAME)
      # Which `Paths` a nested `Paths::X = ...` writes to is not settled here.
      @definitions[name] << Definition.new(nil, nesting, path) if name.includes?("::") && !nesting.empty?
      key = nesting.empty? ? name : "#{nesting.first}::#{name}"
      code = right ? TS.node_text(right, source) : "0"
      @definitions[key] << Definition.new((code if right && certain), nesting, path, code)
      change(right, source, path, nesting, key)
    end

    # Ruby's lookup: each enclosing scope, the innermost one's ancestors, then
    # top level. `B` in `A::B` has to belong to `A`.
    private def locate(reference : String, nesting : Array(String), seen = Set(String).new) : String?
      names = reference.lchop("::").split("::")
      key = names.shift
      unless reference.starts_with?("::")
        key = nesting.compact_map { |scope| own(scope, key) }.first? || nesting.first?.try { |scope| inherited(scope, key, seen) } || key
      end
      names.each { |name| key = own(key, name) || inherited(key, name, seen) || return }
      key
    end

    private def own(owner : String, name : String) : String?
      key = "#{owner}::#{name}"
      key if @definitions.has_key?(key) || @ancestors.has_key?(key)
    end

    private def inherited(owner : String, name : String, seen : Set(String)) : String?
      return unless (ancestors = @ancestors[owner]?) && seen.add?(owner)
      found = Set(String).new
      ancestors.each { |ancestor| locate(ancestor.source.to_s, ancestor.nesting, seen).try { |key| (own(key, name) || inherited(key, name, seen)).try { |hit| found << hit } } }
      # Same-named classes in two files may not share ancestors: name no value.
      return "#{owner}::#{name}" if found.size > 1 && ancestors.any?(&.path.!=(ancestors.first.path))
      found.first?
    end

    # The table as one file sees it: reads an expression in one of `scopes`.
    def view(path : String, scopes : Array(RubySourceIndex::Scope)) : View
      values = {} of {String, Int32?} => Value
      ->(text : String, scope : Int32?) do
        nesting = scope ? scopes[scope].nesting : [] of String
        values[{text, scope}] ||= evaluate(text, nesting, path).try { |value| value.certain && !value.null ? value : value.copy_with(string: RubyStringExpression.string?(text, strings(nesting, path))) }
      end
    end
  end
end
