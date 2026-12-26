require "../../engines/php_engine"
require "../../../miniparsers/php_block_parser"

# The string a CodeIgniter 4 route argument (a `group()` prefix, a route or
# resource path) evaluates to: string literals, `.` concatenation,
# parentheses, `"{$var}"` interpolation, file-level constants, class
# constants of the app and variables written by top-level statements only.
# Anything else is unresolved (nil), and so is an expression with one
# unresolved operand: no fragment of it is reported.
module Analyzer::Php
  class CodeIgniter < PhpEngine
    # What a constant or a variable is set to, and where. `expr` is nil when
    # the write is conditional, repeated or otherwise not readable.
    record ValueWrite, expr : Range(Int32, Int32)?, at : Int32

    # One PHP file as the evaluator reads it. `text` is the source without
    # comments; `code` also has its strings blanked, at the same offsets.
    class PhpSource
      getter path : String
      getter parser : Noir::PhpBlockParser
      @masked : Array(Char)
      # Blocks past MAX_NESTING were blanked.
      getter? truncated : Bool
      getter code : Noir::CharOffsets { Noir::CharOffsets.new(@masked.join) }

      # The block parser recurses once per level.
      MAX_NESTING = 256

      def initialize(@path : String, content : String)
        lexer = Noir::PhpLexer.new(content)
        chars = lexer.without_comments.chars
        depth = 0
        @truncated = false
        lexer.masked.each_with_index do |c, i|
          depth -= 1 if c.in?(')', ']', '}') && depth > 0
          if depth >= MAX_NESTING
            @truncated = true
            chars[i] = ' ' unless c.in?('\n', '\r')
          end
          depth += 1 if c.in?('(', '[', '{')
        end
        @parser = Noir::PhpBlockParser.new(chars.join)
        @masked = @parser.lexer.masked
      end

      def text(range : Range(Int32, Int32)) : String
        @parser.lexer.source(range)
      end

      # Every match of `regex` in code, with its character range.
      def each_match(regex : Regex, & : Regex::MatchData, Int32, Int32 ->) : Nil
        pos = 0
        while match = code.match(regex, pos)
          pos = code.end(match)
          yield match, code.begin(match), pos
        end
      end

      # Index of the nearest non-blank character before `pos`, or -1.
      private def before(pos : Int32) : Int32
        pos -= 1
        while pos >= 0 && @masked[pos].whitespace?
          pos -= 1
        end
        pos
      end

      private def after(pos : Int32) : Int32
        while @masked[pos]?.try(&.whitespace?)
          pos += 1
        end
        pos
      end

      # The identifier ending at `pos` (inclusive), or "".
      private def word_at(pos : Int32) : String
        stop = pos + 1
        while pos >= 0 && (@masked[pos] == '_' || @masked[pos].alphanumeric?)
          pos -= 1
        end
        @masked[(pos + 1)...stop].join
      end

      private def statement_start?(pos : Int32) : Bool
        previous = before(pos)
        @parser.path(pos).empty? && (previous < 0 || @masked[previous].in?(';', '}'))
      end

      # ---- constants --------------------------------------------------------

      NAMESPACE_RE    = /(?<![\w$>:\\])namespace\b(?!\s*\\)\s*([\w\\]*)/i
      CONST_IMPORT_RE = /(?<![\w$>:\\])use\s+[^;()]*\bconst\b[^;]*/i
      CONST_RE        = /(?<![\w$>:\\])const\s+(?:[?\\\w|&]+\s+)?([A-Za-z_]\w*)\s*=/i
      CONST_NEXT_RE   = /\G,\s*([A-Za-z_]\w*)\s*=/
      DEFINE_RE       = /(?<![\w$>:\\])(?:\\?defined\s*\(\s*\)\s*(?:\|\||or\b)\s*)?\\?define\s*\(/i
      CONST_NAME_RE   = /\A(['"])([A-Za-z_][\w\\]*)\1\z/
      GUARD_NAME_RE   = /\A\\?defined\s*\(\s*(['"])([A-Za-z_][\w\\]*)\1/i

      getter namespace : String? { code.match(NAMESPACE_RE, 0).try(&.[1].presence) }

      # Whether names can be qualified: the file is in one namespace at most.
      getter? qualifiable : Bool { code.content.scan(NAMESPACE_RE).size <= 1 }

      # Names a `use const` brings in; they are defined in another file.
      getter constant_imports : Set(String) do
        names = Set(String).new
        each_match(CONST_IMPORT_RE) { |match, _, _| match[0].scan(/\w+/) { |name| names << name[0] } }
        names
      end

      # Every constant the file defines: `NAME` or `Name\Space\NAME`, and
      # `Name\Space\Klass::NAME` for the constants of a class.
      getter constants : Hash(String, ValueWrite) do
        found = {} of String => ValueWrite
        if qualifiable?
          each_match(CONST_RE) { |match, start, stop| read_const(found, match[1], start, stop) }
          each_match(DEFINE_RE) { |_, start, stop| read_define(found, start, stop - 1) }
        end
        found
      end

      @dynamic_defines = false

      # Whether a constant of the file cannot be told: `define($name, …)`, or
      # code this class does not read as a whole.
      def unreadable_constants? : Bool
        constants
        @dynamic_defines || truncated? || !qualifiable?
      end

      private def add_constant(found : Hash(String, ValueWrite), name : String, expr : Range(Int32, Int32)?, at : Int32) : Nil
        found[name] = ValueWrite.new(found.has_key?(name) ? nil : expr, at)
      end

      private def read_const(found : Hash(String, ValueWrite), name : String, start : Int32, stop : Int32) : Nil
        path = @parser.path(start)
        owner = namespace.try { |ns| "#{ns}\\" } || ""
        if klass = path.reverse_each.find(&.kind.class?)
          return unless path.size == 1 && klass.name
          owner += "#{klass.name}::"
        end
        loop do
          finish = @parser.lexer.expression_end(stop)
          add_constant(found, "#{owner}#{name}", klass || path.empty? ? stop...finish : nil, start)
          return unless following = code.match(CONST_NEXT_RE, finish)
          name, stop = following[1], code.end(following)
        end
      end

      # `define('X', expr);`, alone or behind `defined('X') ||`.
      private def read_define(found : Hash(String, ValueWrite), start : Int32, open : Int32) : Nil
        args = @parser.array_entries(open) || return
        name = args[0]?.try { |arg| text(arg.value).match(CONST_NAME_RE) }.try(&.[2])
        return @dynamic_defines = true unless name
        guard = text(start...open).match(GUARD_NAME_RE)
        close = @parser.close_of(open) || return
        plain = args.size > 1 && statement_start?(start) && @masked[after(close + 1)]? == ';' && (guard.nil? || guard[2] == name)
        add_constant(found, name.gsub("\\\\", "\\"), plain ? args[1].value : nil, start)
      end

      # ---- variables --------------------------------------------------------

      # Writes a variable the scan below cannot see.
      DYNAMIC_WRITE_RE = /\$\s*[${]|(?<![\w$>:])(?:extract|parse_str|eval)\s*\(|(?<![\w$>:])goto\b/i
      INCLUDE_RE       = /(?<![\w$>:])(?:include|require)(?:_once)?\b/i
      SCOPE_IMPORT_RE  = /(?<![\w$>:])(?:global|static)\s+\$[^;]*/i
      VARIABLE_RE      = /\$(\w+)/
      # What follows a variable that is changed, or is not a plain string.
      MUTATION_RE = /\G\s*(?:(?:\.|\?\?|\*\*|<<|>>|[-+*\/%&|^])=|\+\+|--|\[|\(|->|\?->|::)/
      # `word (` around a variable that only reads it. Any other call may take
      # it by reference, except the router's own.
      READING_HEADS = Set{"", "if", "elseif", "while", "for", "foreach", "switch", "match", "use", "isset", "empty",
                          "echo", "print", "return", "and", "or", "xor", "array", "exit", "die"}
      LOOP_KINDS = {Noir::PhpBlockParser::Kind::Foreach, Noir::PhpBlockParser::Kind::For,
                    Noir::PhpBlockParser::Kind::While, Noir::PhpBlockParser::Kind::Do}

      getter? dynamic_writes : Bool { code.content.matches?(DYNAMIC_WRITE_RE) }

      # Each `include`: it runs in the scope it is in and may write any
      # variable there.
      private getter includes : Array(Int32) do
        found = [] of Int32
        each_match(INCLUDE_RE) { |_, start, _| found << start }
        found
      end

      private getter mentions : Hash(String, Array(Int32)) do
        found = Hash(String, Array(Int32)).new
        each_match(VARIABLE_RE) { |match, start, _| (found[match[1]] ||= [] of Int32) << start }
        found
      end

      private getter scope_imports : Set(String) do
        names = Set(String).new
        each_match(SCOPE_IMPORT_RE) { |match, _, _| match[0].scan(VARIABLE_RE) { |name| names << name[1] } }
        names
      end

      # Innermost unclosed `(` / `[` / `{` around each character, or -1.
      private getter openers : Array(Int32) do
        stack = [] of Int32
        @masked.map_with_index do |c, i|
          stack.pop? if c.in?(')', ']', '}')
          around = stack.last? || -1
          stack << i if c.in?('(', '[', '{')
          around
        end
      end

      @writes = {} of String => Array(ValueWrite)?

      # The write `$name` holds where `at` runs, or nil when that is not
      # certain: every write in the file must be a top-level `$name = expr;`,
      # and a closure around `at` must capture the variable by value. Such a
      # closure is taken to run where it is written, as a group callback does.
      def variable(name : String, at : Int32) : ValueWrite?
        return if dynamic_writes? || scope_imports.includes?(name)
        around = @parser.path(at)
        units = around.select(&.code_unit?)
        return unless units.all? { |unit| captures?(unit, name) }
        writes = @writes.fetch(name) { @writes[name] = read_writes(name) } || return
        from = units.first?.try(&.start) || at
        index = (writes.bsearch_index { |write| write.at >= from } || writes.size) - 1
        # What an assignment evaluates sees the variable as it was before.
        index -= 1 if index >= 0 && writes[index].expr.try(&.includes?(from))
        return if index < 0
        write = writes[index]
        write unless includes.any? do |pos|
                       nodes = @parser.path(pos)
                       next false unless pos > write.at && (pos < at || nodes.any? { |node| LOOP_KINDS.includes?(node.kind) })
                       (nodes.select(&.code_unit?) - units).empty?
                     end
      end

      # Whether `$name` is used anywhere but at `known`, where it is written
      # and in the `use (…)` lists that capture it.
      def used_elsewhere?(name : String, known : Array(Int32)) : Bool
        writes = read_writes(name) || return true
        (mentions[name]? || return false).any? do |pos|
          next false if known.includes?(pos) || writes.any? { |write| write.at == pos }
          !@parser.path(pos).reverse_each.find(&.code_unit?).try(&.uses).try(&.includes?(pos))
        end
      end

      # A regex for the calls of a function by its name, or of a closure by
      # the variable it is assigned to.
      def call_pattern(unit : Noir::PhpBlockParser::Node) : Regex?
        name = unit.name
        return Regex.new("(?<!\\$routes->)(?<![\\w$])#{Regex.escape(name)}\\s*\\(", Regex::Options::IGNORE_CASE) if name
        pos = before(unit.start)
        pos = before(pos - 5) if word_at(pos).downcase == "static"
        return unless pos > 0 && @masked[pos] == '='
        name = word_at(before(pos))
        /\$#{name}\s*\(/ unless name.empty?
      end

      # The entries of an array literal that is the whole of `range`.
      def array_entries(range : Range(Int32, Int32)) : Array(Noir::PhpBlockParser::ArrayEntry)?
        return unless head = text(range).match(/\A\s*(?:array\s*(?=\()|(?=\[))/i)
        open = range.begin + head.end(0)
        close = @parser.close_of(open) || return
        @parser.array_entries(open) if close < range.end && after(close + 1) >= range.end
      end

      private def captures?(unit : Noir::PhpBlockParser::Node, name : String) : Bool
        return false if unit.head.try { |head| names_variable?(head, name) }
        unit.kind.arrow_fn? || (unit.kind.closure? && !!unit.uses.try { |uses| names_variable?(uses, name) })
      end

      private def names_variable?(range : Range(Int32, Int32), name : String) : Bool
        text(range).scan(VARIABLE_RE).any? { |match| match[1] == name }
      end

      private def read_writes(name : String) : Array(ValueWrite)?
        writes = [] of ValueWrite
        (mentions[name]? || return).each do |pos|
          # A parameter is another variable.
          next if @parser.path(pos).reverse_each.find(&.code_unit?).try(&.head).try(&.includes?(pos))
          stop = after(pos + name.size + 1)
          if @masked[stop]? == '=' && !@masked[stop + 1]?.in?('=', '>')
            finish = @parser.lexer.expression_end(stop + 1)
            return unless statement_start?(pos) && @masked[finish]? == ';'
            writes << ValueWrite.new((stop + 1)...finish, pos)
          elsif code.match(MUTATION_RE, pos + name.size + 1) || mutated_by_context?(pos)
            return
          end
        end
        writes
      end

      # Whether what is around the mention at `pos` may write the variable:
      # `++$x`, `&$x`, `foreach (… as $x)`, `[$x] = …`, `unset($x)`, `f($x)`.
      private def mutated_by_context?(pos : Int32) : Bool
        previous = before(pos)
        return true if reference_or_step?(previous) || word_at(previous).downcase == "as"
        opener = openers[pos]
        while opener >= 0 && @masked[opener] == '['
          outside = before(opener)
          # `$list[$x]` reads it.
          return false if outside >= 0 && (@masked[outside].in?(']', ')') || @masked[outside].alphanumeric? || @masked[outside] == '_') && word_at(outside).downcase != "as"
          return true if word_at(outside).downcase == "as"
          follows = after((@parser.close_of(opener) || return true) + 1)
          return true if @masked[follows]? == '=' && !@masked[follows + 1]?.in?('=', '>')
          previous = outside
          opener = openers[opener]
        end
        return false unless opener >= 0 && @masked[opener] == '('
        called = before(opener)
        head = word_at(called).downcase
        start = called - head.size + 1
        # A method, `$callable(…)`, `\name(…)` or `expr(…)(…)`: not a keyword.
        if start > 0 && @masked[start - 1].in?('>', ':', '$', '\\') || (head.empty? && called >= 0 && @masked[called].in?(')', ']', '}'))
          return start < 9 || @masked[(start - 9)...start].join != "$routes->"
        end
        return @masked[previous] == '>' && @masked[previous - 1] == '=' if head == "foreach"
        !READING_HEADS.includes?(head)
      end

      private def reference_or_step?(previous : Int32) : Bool
        return false if previous < 0
        c = @masked[previous]
        doubled = previous > 0 && @masked[previous - 1] == c
        c == '&' ? !doubled : (c.in?('+', '-') && doubled)
      end
    end

    # The files read while one routes file is evaluated. `budget` bounds the
    # operands one argument may expand to.
    private class RouteValues
      getter routes : PhpSource
      getter sources = {} of String => PhpSource?
      getter callbacks : RouteCallbacks
      property budget = 0

      def initialize(@routes : PhpSource, @callbacks : RouteCallbacks)
        @sources[@routes.path] = @routes
      end
    end

    # Where an expression is written: its file and position, and the class
    # `self::` names.
    private record ValueScope, source : PhpSource, at : Int32, klass : String? = nil

    # Whether the argument at `range` is one string literal.
    private def lone_literal?(range : Range(Int32, Int32), source : PhpSource) : Bool
      source.text(range).matches?(LONE_LITERAL_RE)
    end

    VALUE_MAX_DEPTH    =   8
    VALUE_MAX_OPERANDS = 500

    LONE_LITERAL_RE  = /\A\s*(['"])([^'"]+)\1\s*\z/
    VALUE_SINGLE_RE  = /\G\s*'((?:[^'\\]++|\\.)*+)'/m
    VALUE_DOUBLE_RE  = /\G\s*"((?:[^"\\]++|\\.)*+)"/m
    VALUE_VAR_RE     = /\G\s*\$([A-Za-z_]\w*)/
    VALUE_MEMBER_RE  = /\G\s*(\\?[A-Za-z_][\w\\]*)::([A-Za-z_]\w*)/
    VALUE_CONST_RE   = /\G\s*(\\?[A-Za-z_][\w\\]*)/
    VALUE_OPEN_RE    = /\G\s*\(/
    VALUE_CLOSE_RE   = /\G\s*\)/
    VALUE_CONCAT_RE  = /\G\s*\.(?![=.])/
    VALUE_END_RE     = /\G\s*\z/
    INTERPOLATED_RE  = /\\.|\$\{(\w++)\}|\{\$(\w++)\}|\$([A-Za-z_]\w*+)(?!->|\?->|\[)/m
    DYNAMIC_VALUE_RE = /\$[A-Za-z_{]|\{\$/
    # Escapes other than `\\`, `\"` and `\$` that change the string.
    SPECIAL_ESCAPE_RE = /\G\\[nrtvefxu0-7{]/

    # Set by the framework before a routes file runs, so a guarded `define`
    # of one in the app has no effect.
    RUNTIME_CONSTANTS = Set{"ENVIRONMENT", "CI_DEBUG", "SHOW_DEBUG_BACKTRACE", "APPPATH", "ROOTPATH", "SYSTEMPATH",
                            "WRITEPATH", "TESTPATH", "FCPATH", "HOMEPATH", "CONFIGPATH", "PUBLICPATH", "VENDORPATH"}

    # The string the argument at `range` of the routes file evaluates to.
    private def route_string(range : Range(Int32, Int32), values : RouteValues) : String?
      values.budget = VALUE_MAX_OPERANDS
      expr = values.routes.text(range)
      scope = ValueScope.new(values.routes, range.begin)
      # A lone literal reads as written, with `\\` as one backslash. A variable
      # in it that does not resolve stays, and becomes a `{name}` placeholder
      # of the URL.
      if lone = expr.match(LONE_LITERAL_RE)
        return lone[2].gsub("\\\\", "\\") unless lone[1] == "\"" && lone[2].includes?('$')
        return lone[2].gsub(INTERPOLATED_RE) do |written, match|
          next "\\" if written == "\\\\"
          name = match[1]? || match[2]? || match[3]?
          value = name.try { |found| variable_value(found, scope, values, 0) }
          value && !value.matches?(DYNAMIC_VALUE_RE) ? value : written
        end
      end
      value = eval_string(expr, scope, values, 0)
      value unless value.try(&.matches?(DYNAMIC_VALUE_RE))
    end

    private def eval_string(expr : String, scope : ValueScope, values : RouteValues, depth : Int32) : String?
      value, pos = eval_concat(expr, 0, scope, values, depth) || return
      value if expr.match(VALUE_END_RE, pos)
    end

    # `operand . operand …` from `pos`, and where it stops.
    private def eval_concat(expr : String, pos : Int32, scope : ValueScope, values : RouteValues, depth : Int32) : Tuple(String, Int32)?
      return if depth > VALUE_MAX_DEPTH
      value = String::Builder.new
      loop do
        return if (values.budget -= 1) < 0
        piece, pos = eval_operand(expr, pos, scope, values, depth) || return
        value << piece
        concat = expr.match(VALUE_CONCAT_RE, pos) || return {value.to_s, pos}
        pos = concat.end(0)
      end
    end

    private def eval_operand(expr : String, pos : Int32, scope : ValueScope, values : RouteValues, depth : Int32) : Tuple(String, Int32)?
      if m = expr.match(VALUE_SINGLE_RE, pos)
        {m[1].gsub(/\\([\\'])/, "\\1"), m.end(0)}
      elsif m = expr.match(VALUE_DOUBLE_RE, pos)
        double_quoted(m[1], scope, values, depth).try { |value| {value, m.end(0)} }
      elsif m = expr.match(VALUE_OPEN_RE, pos)
        value, stop = eval_concat(expr, m.end(0), scope, values, depth + 1) || return
        expr.match(VALUE_CLOSE_RE, stop).try { |close| {value, close.end(0)} }
      elsif m = expr.match(VALUE_VAR_RE, pos)
        variable_value(m[1], scope, values, depth).try { |value| {value, m.end(0)} }
      elsif m = expr.match(VALUE_MEMBER_RE, pos)
        class_constant_value(m[1], m[2], scope, values, depth).try { |value| {value, m.end(0)} }
      elsif m = expr.match(VALUE_CONST_RE, pos)
        constant_value(m[1], scope, values, depth).try { |value| {value, m.end(0)} }
      end
    end

    # The value of a double-quoted literal, nil when a variable in it does
    # not resolve or it has an escape that is not a plain character.
    private def double_quoted(body : String, scope : ValueScope, values : RouteValues, depth : Int32) : String?
      resolved = true
      value = body.gsub(INTERPOLATED_RE) do |written, match|
        if name = match[1]? || match[2]? || match[3]?
          variable_value(name, scope, values, depth) || (resolved = false; "")
        else
          resolved = false if written.matches?(SPECIAL_ESCAPE_RE)
          written[1].in?('\\', '"', '$') ? written[1].to_s : written
        end
      end
      value if resolved && !value.matches?(DYNAMIC_VALUE_RE)
    end

    private def variable_value(name : String, scope : ValueScope, values : RouteValues, depth : Int32) : String?
      write = scope.source.variable(name, scope.at) || return
      eval_string(scope.source.text(write.expr || return), scope.copy_with(at: write.at), values, depth + 1)
    end

    # `NAME` is the namespace's constant when there is one, else the global.
    private def constant_value(ref : String, scope : ValueScope, values : RouteValues, depth : Int32) : String?
      source = scope.source
      name = ref.lchop('\\')
      return if name.includes?('\\') || RUNTIME_CONSTANTS.includes?(name) || !source.qualifiable?
      candidates = [name]
      unless ref.starts_with?('\\')
        return if source.constant_imports.includes?(name)
        source.namespace.try { |namespace| candidates.unshift("#{namespace}\\#{name}") }
      end
      candidates.each do |key|
        next unless found = constant_definition(key, source, values)
        definition, defined_in = found
        return eval_string(defined_in.text(definition.expr || return), ValueScope.new(defined_in, definition.at), values, depth + 1)
      end
      nil
    end

    # Who defines `key`, as the process sees it when `source` runs:
    # app/Config/Constants.php, which runs first, else `source` itself. A
    # name that another file may have defined before is unreadable: `defined()
    # ||` and a second definition both keep the value that came first.
    private def constant_definition(key : String, source : PhpSource, values : RouteValues) : Tuple(ValueWrite, PhpSource)?
      constants = app_source("Config/Constants.php", values)
      defined_in = constants && constants.constants.has_key?(key) ? constants : source
      return {ValueWrite.new(nil, 0), defined_in} if defined_before?(key, defined_in, values)
      defined_in.constants[key]?.try { |found| {found, defined_in} }
    end

    # Whether a file other than `defined_in` may define `key` before it does.
    private def defined_before?(key : String, defined_in : PhpSource, values : RouteValues) : Bool
      return true if defined_in.unreadable_constants?
      app = app_directory(values.routes.path) || return false
      at = Noir::PathScope.expand(defined_in.path)
      constants = File.join(app, "Config/Constants.php")
      return true if at != constants && php_source(constants, values).try(&.unreadable_constants?)
      constant_files(key.split('\\').last, app).any? do |path|
        file = Noir::PathScope.expand(path)
        next false if file == at
        routes = file.ends_with?("Config/Routes.php")
        # The app's routes file runs before the ones of its modules, and
        # Constants.php before both and all of app/ but Paths.php.
        next false if routes && at == File.join(app, "Config/Routes.php")
        next false if at == constants && (routes || (file.starts_with?("#{app}/") && !file.ends_with?("/Config/Paths.php")))
        php_source(path, values).try { |other| other.constants.has_key?(key) || other.unreadable_constants? } || false
      end
    end

    @constant_files = {} of Tuple(String, String) => Array(String)

    # The PHP files of an application that may define a constant `name`: the
    # ones that write the name as a definition does, and a front controller
    # that defines names it computes. A front controller may sit outside the
    # project (`public_html/index.php` beside it).
    private def constant_files(name : String, app : String) : Array(String)
      @constant_files[{app, name}] ||= begin
        project = Noir::PathScope.normalize_root(File.dirname(app))
        written = /['"\\]#{name}['"]|\b#{name}\s*=(?![=>])/
        get_files_by_extension(".php").select do |path|
          front = File.basename(path) == "index.php"
          next false unless front || Noir::PathScope.under_normalized_root?(Noir::PathScope.expand(path), project)
          content = read_file_content(path)
          next false unless (content.includes?(name) && content.matches?(written)) || (front && content.matches?(DYNAMIC_DEFINE_RE))
          owner = app_directory(path)
          owner == app || (front && owner.nil?)
        end
      end
    end

    DYNAMIC_DEFINE_RE = /\bdefine\s*\(\s*[^\s'"]/i

    # `Klass::NAME` of a class under `App\` or `Config\` that declares it
    # itself. An inherited or vendor constant is not read.
    private def class_constant_value(ref : String, name : String, scope : ValueScope, values : RouteValues, depth : Int32) : String?
      source = scope.source
      return if ref.downcase.in?("static", "parent") || !source.qualifiable?
      if ref.downcase == "self"
        fqcn = scope.klass || return
      else
        fqcn = qualify_class(ref, parse_use_imports(import_section(source)), source.namespace)
        root, _, rest = fqcn.partition('\\')
        return if rest.empty?
        file = "#{rest.gsub('\\', '/')}.php"
        case root
        when "App"    then source = app_source(file, values) || return
        when "Config" then source = app_source("Config/#{file}", values) || return
        else               return
        end
      end
      definition = source.constants["#{fqcn}::#{name}"]? || return
      eval_string(source.text(definition.expr || return), ValueScope.new(source, definition.at, fqcn), values, depth + 1)
    end

    # The file's code up to its first class, whose body may `use` traits.
    private def import_section(source : PhpSource) : String
      source.code.slice(0, source.parser.declarations.first?.try(&.start) || source.parser.lexer.masked.size)
    end

    private def app_source(relative : String, values : RouteValues) : PhpSource?
      app_directory(values.routes.path).try { |app| php_source(File.join(app, relative), values) }
    end

    private def php_source(path : String, values : RouteValues) : PhpSource?
      values.sources.fetch(path) do
        content = read_file_content(path) if CodeLocator.instance.source_file?(path)
        values.sources[path] = content ? PhpSource.new(path, content) : nil
      end
    end

    # The `app/` directory of the application a routes file belongs to: its
    # own, or for a module's file the one beside or above the module.
    private def app_directory(path : String) : String?
      directory = Noir::PathScope.expand(path)
      while (parent = File.dirname(directory)) != directory
        directory = parent
        app = File.join(directory, "app")
        return app if {"Constants", "App", "Routes"}.any? { |name| CodeLocator.instance.source_file?(File.join(app, "Config/#{name}.php")) }
      end
      nil
    end
  end
end
