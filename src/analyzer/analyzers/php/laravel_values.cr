require "../../engines/php_engine"
require "../../../miniparsers/php_block_parser"

# The string a Laravel route argument evaluates to: a group's
# `prefix(...)` / `'prefix' =>` value, or a route path that names a
# constant. A small evaluator over PHP expressions: string literals, `.`
# concatenation, parentheses, `config(...)` with a literal default, class
# constants (`Paths::PREFIX`, `self::BASE . '/n'`, also inherited from a
# parent class, an interface or a trait), backed enum cases
# (`Ver::V3->value`) and variables assigned by straight-line statements
# (read in order, through a closure's `use` list or an arrow function).
# Anything else is unresolved (nil), and so is a concatenation with one
# unresolved operand: no fragment of it is reported.
module Analyzer::Php
  class Laravel < PhpEngine
    # Every write to a variable in one text, by name, in source order: where
    # it is, the code unit it is in (nil: the text's top level), and the
    # expression assigned when it is a plain `$name = expr;` statement that
    # runs unconditionally in that unit (nil for any other write). A name in
    # `poisoned` is written through a reference or `global`; `dynamic` text
    # (`$$x`, `extract()`, or no prefix that reads a variable) reads none.
    record VarWrite, pos : Int32, unit : Noir::PhpBlockParser::Node?, expr : String?
    record VarTable, writes : Hash(String, Array(VarWrite)), poisoned : Set(String), dynamic : Bool

    NO_VARS     = VarTable.new(Hash(String, Array(VarWrite)).new, Set(String).new, true)
    NO_CAPTURES = {} of String => String?

    # Where an expression is evaluated: the file (`config()` and PSR-4
    # lookups start there), its `use` imports and namespace, the class
    # `self::` names, the variable writes of the text, the values the text
    # sees on entry (a group closure body: what it captured, nil when not
    # known), the parser of the text those positions index, and the position
    # of the expression in it.
    # For a route file's path: what `base_path()` is, and the loops bind.
    record ValueScope, file : String, imports : Hash(String, String), namespace : String? = nil, klass : String? = nil,
      vars : VarTable = NO_VARS, parser : Noir::PhpBlockParser? = nil, at : Int32 = 0,
      captured : Hash(String, String?) = NO_CAPTURES, base : String = "", bound : Hash(String, LoopBinding)? = nil

    # One class-like declaration: its `const` / enum `case` initializers
    # (`NAME` or `Case->value` => source), and the types it inherits
    # constants from, in lookup order (traits, parent, interfaces).
    private record ClassDecl, members : Hash(String, String), parent : String?, supers : Array(String)

    # A class file read once: FQCN => declaration, and the scope its
    # initializers are evaluated in.
    private record ClassConstants, scope : ValueScope, classes : Hash(String, ClassDecl)

    # A supertype on the way to a constant has no file in the app.
    private struct UnreadSupertype
    end

    @class_constants = {} of String => ClassConstants

    VALUE_MAX_DEPTH  = 8
    LONE_LITERAL_RE  = /\A\s*(['"])([^'"]*)\1\s*\z/
    VALUE_LITERAL_RE = /\G\s*(['"])([^'"\\$]*)\1/
    VALUE_CONST_RE   = /\G\s*(\\?[A-Za-z_][\w\\]*)::(?!class\b)(\w+)(\s*->\s*value\b)?(?!\w|\s*(?:[(\[]|::|->))/
    VALUE_VAR_RE     = /\G\s*\$(\w+)(?!\w|\s*(?:[(\[]|::|->))/
    VALUE_CONFIG_RE  = /\G\s*config\s*\(/
    VALUE_PAREN_RE   = /\G\s*\(/
    VALUE_CONCAT_RE  = /\G\s*\.(?!=)/
    VALUE_END_RE     = /\G\s*\z/
    CLASS_MEMBER_RE  = /\b(?:const|case|use)\b/
    CONST_DECL_RE    = /\G(?:const\s+(?:\??[\w\\]+(?:\s*[|&]\s*\??[\w\\]+)*\s+)?|case\s+)([A-Za-z_]\w*)\s*=/
    CONST_NEXT_RE    = /\G\s*,\s*([A-Za-z_]\w*)\s*=/
    SCALAR_ASSIGN_RE = /(?<![\w$>:])\$(\w+)\s*=(?![=>])/
    PREFIX_VAR_RE    = /prefix['"]?\s*(?:\(|=>)[^;)\]$]*+\$/i
    # A route path argument that reads a variable: `Route::get($base, …)`,
    # `Route::get('/x/' . $base, …)`, `Route::get("/$base/x", …)`. Each chain
    # call is atomic, so a long `->a()->b()->…` chain is read in linear time
    # rather than retried in every split.
    PATH_VAR_RE = /Route::(?>\w+\s*\([^;]*?\)\s*->\s*)*\w+\s*\(\s*(?:(?:\[[^\]]*\]|['"][^'"]*['"])\s*,\s*)?(?:\$|"[^"]*\$|['"][^'"]*['"]\s*\.\s*\$)/
    # `Mcp::web($uri, …)` takes the same path shapes and is not a `Route::`
    # call, so the pattern above does not see it. Without a variable table
    # the registration is skipped, and a closure does not capture the variable.
    MCP_PATH_VAR_RE = /Mcp::web\s*\(\s*(?:\$|"[^"]*\$|['"][^'"]*['"]\s*\.\s*\$)/

    # `expr` as a string, or nil when any part of it is not one.
    protected def eval_php_string(expr : String, scope : ValueScope, depth : Int32 = 0) : String?
      return if depth > VALUE_MAX_DEPTH
      # A lone literal reads as written, `$` included, as the prefix regexes
      # this replaces did; inside a concatenation it must be plain.
      if depth == 0 && (lone = expr.match(LONE_LITERAL_RE)) && !(scope.bound && lone[2].includes?('$'))
        return lone[2]
      end
      value = String::Builder.new
      pos = 0
      loop do
        piece, pos = eval_php_operand(expr, pos, scope, depth) || return
        value << piece
        return value.to_s if expr.match(VALUE_END_RE, pos)
        pos = (expr.match(VALUE_CONCAT_RE, pos) || return).end(0)
      end
    end

    private def eval_php_operand(expr : String, pos : Int32, scope : ValueScope, depth : Int32) : Tuple(String, Int32)?
      found = eval_file_operand(expr, pos, scope, depth) if scope.bound
      return found if found
      if m = expr.match(VALUE_LITERAL_RE, pos)
        {m[2], m.end(0)}
      elsif m = expr.match(VALUE_CONFIG_RE, pos)
        close = php_scan(expr, m.end(0), "")
        return unless expr[close]? == ')'
        call = expr[m.begin(0)..close].strip
        resolved = resolve_config_calls(call, scope.file)
        resolved != call && (lone = resolved.match(LONE_LITERAL_RE)) ? {lone[2], close + 1} : nil
      elsif m = expr.match(VALUE_PAREN_RE, pos)
        close = php_scan(expr, m.end(0), "")
        return unless expr[close]? == ')'
        eval_php_string(expr[m.end(0)...close], scope, depth + 1).try { |inner| {inner, close + 1} }
      elsif m = expr.match(VALUE_CONST_RE, pos)
        php_constant(m[1], "#{m[2]}#{m[3]? ? "->value" : ""}", scope, depth).try { |constant| {constant, m.end(0)} }
      elsif m = expr.match(VALUE_VAR_RE, pos)
        php_variable(m[1], scope, depth).try { |var| {var, m.end(0)} }
      end
    end

    LOOP_KINDS = {Noir::PhpBlockParser::Kind::Foreach, Noir::PhpBlockParser::Kind::For,
                  Noir::PhpBlockParser::Kind::While, Noir::PhpBlockParser::Kind::Do}

    # The value `$name` holds at `scope.at`: the last write before it in the
    # same code unit, when that is a straight-line assignment and no loop
    # around `at` writes it again; with no such write, what a closure
    # captured by value (`use ($name)`, or any variable in an arrow
    # function) where it was created, or what the text saw on entry.
    protected def php_variable(name : String, scope : ValueScope, depth : Int32) : String?
      source = variable_source(name, scope, depth)
      source.is_a?(Tuple) ? eval_php_string(source[0], source[1], depth + 1) : source
    end

    # The expression `$name` was assigned and where, or the value it is bound to.
    private def variable_source(name : String, scope : ValueScope, depth : Int32) : Tuple(String, ValueScope) | String?
      table = scope.vars
      parser = scope.parser || return
      path = parser.path(scope.at)
      if (binding = scope.bound.try(&.[name]?)) && (from = path.index(binding.loop)) && path[from..].none?(&.code_unit?)
        return binding.value
      end
      return if depth > VALUE_MAX_DEPTH || table.dynamic || table.poisoned.includes?(name)
      unit_index = path.rindex(&.code_unit?)
      unit = unit_index.try { |i| path[i] }
      writes = (table.writes[name]? || [] of VarWrite).select { |write| write.unit == unit }
      inner = unit_index ? path[(unit_index + 1)..] : path
      last = writes.reverse_each.find { |write| write.pos < scope.at }
      rewritten = inner.reverse_each.find { |node| LOOP_KINDS.includes?(node.kind) && writes.any? { |w| node.start <= w.pos < node.stop } }
      # In a bound loop, the iteration's own assignment is the value.
      return if rewritten && !(scope.bound && last && last.pos >= rewritten.start)
      if last
        return if scope.bound && !(parser.path(last.pos) - path).empty?
        return {last.expr || return, scope.copy_with(at: last.pos)}
      end
      return scope.captured[name]? unless unit
      # A parameter, or a scope that does not capture: unknown.
      return if unit.head.try { |head| parser.lexer.source(head).matches?(/\$#{name}\b/) }
      # By value: a `use (&$name)` reference poisoned the name above.
      captures = unit.kind.arrow_fn? || unit.uses.try { |list| parser.lexer.source(list).matches?(/\$#{name}\b/) }
      return unless captures && unit.start > 0
      variable_source(name, scope.copy_with(at: unit.start - 1), depth + 1)
    end

    # `ref::name`: `self`/`static` is the scope's class, `parent` its
    # parent, any other name is resolved through the imports and namespace
    # to a class file under the app's PSR-4 roots. A constant the class does
    # not declare is looked up in what it inherits.
    private def php_constant(ref : String, name : String, scope : ValueScope, depth : Int32) : String?
      if ref.in?("self", "static", "parent")
        fqcn, file = (scope.klass || return), scope.file
        if ref == "parent"
          fqcn = class_constants(file).classes[fqcn]?.try(&.parent) || return
          file = php_class_file(fqcn, scope.file) || return
        end
      else
        fqcn = qualify_class(ref, scope.imports, scope.namespace)
        file = php_class_file(fqcn, scope.file) || return
      end
      found = inherited_constant(fqcn, file, name, depth)
      return unless found.is_a?(Tuple)
      initializer, declared_in = found
      eval_php_string(initializer, declared_in, depth + 1)
    end

    # The initializer of `name` as `fqcn` sees it and the scope it is
    # written in; nil when neither the class nor anything it inherits
    # declares it, `UnreadSupertype` when a supertype is checked before it
    # is found but has no file in the app (a vendor parent may declare it).
    private def inherited_constant(fqcn : String, file : String, name : String, depth : Int32) : Tuple(String, ValueScope) | UnreadSupertype?
      return UnreadSupertype.new if depth > VALUE_MAX_DEPTH
      constants = class_constants(file)
      decl = constants.classes[fqcn]? || return UnreadSupertype.new
      if initializer = decl.members[name]?
        return {initializer, constants.scope.copy_with(klass: fqcn)}
      end
      decl.supers.each do |super_fqcn|
        super_file = php_class_file(super_fqcn, file) || return UnreadSupertype.new
        found = inherited_constant(super_fqcn, super_file, name, depth + 1)
        return found if found
      end
      nil
    end

    private def php_class_file(fqcn : String, from : String) : String?
      {composer_project_root(from), php_base_path_for(from)}.each do |root|
        next if root.empty?
        path = app_class_path(fqcn, root)
        return path if path && File.exists?(path)
      end
      nil
    end

    CLASS_EXTENDS_LIST_RE = /\bextends\s+([\w\\\s,]+?)\s*(?:\bimplements\b|\z)/
    CLASS_IMPLEMENTS_RE   = /\bimplements\s+([\w\\\s,]+?)\s*\z/
    CLASS_TRAIT_USE_RE    = /\buse\s+([\w\\]+(?:\s*,\s*[\w\\]+)*)\s*[;{]/

    # The `const` and enum `case` initializers of every class `file`
    # declares, and what each inherits from, parsed once per file: route
    # files repeat a constant often.
    private def class_constants(file : String) : ClassConstants
      if cached = @source_cache_mutex.synchronize { @class_constants[file]? }
        return cached
      end
      content = php_code(read_file_content(file))
      parser = Noir::PhpBlockParser.new(content)
      masked = parser.lexer.masked
      code = masked.join
      namespace = code.match(NAMESPACE_DECL_RE).try(&.[1])
      declarations = parser.declarations
      # The file's imports, not a class body's trait `use`.
      imports = parse_use_imports(content[0, declarations.first?.try(&.start) || content.size])
      qualify = ->(list : String) { list.split(',').map(&.strip).reject(&.empty?).map { |ref| qualify_class(ref, imports, namespace) } }
      classes = {} of String => ClassDecl
      declarations.each do |klass|
        next unless name = klass.name
        members = {} of String => String
        traits = [] of String
        pos = klass.body.begin
        while (keyword = code.match(CLASS_MEMBER_RE, pos)) && keyword.begin(0) < klass.body.end
          pos = keyword.end(0)
          # A member of this class, not a `case` of a switch in a method.
          next unless parser.path(keyword.begin(0)).last? == klass
          if keyword[0] == "use"
            code.match(CLASS_TRAIT_USE_RE, keyword.begin(0)).try { |use| traits.concat(qualify.call(use[1])) if use.begin(0) == keyword.begin(0) }
            next
          end
          next unless decl = code.match(CONST_DECL_RE, keyword.begin(0))
          suffix = decl[0].starts_with?("case") ? "->value" : ""
          while decl
            stop = php_scan(masked, decl.end(0), ",;")
            members["#{decl[1]}#{suffix}"] = parser.lexer.source(decl.end(0)...stop).strip
            decl = masked[stop]? == ',' ? code.match(CONST_NEXT_RE, stop) : nil
          end
        end
        header = code[klass.start...Math.max(klass.start, klass.body.begin - 1)]
        extends = header.match(CLASS_EXTENDS_LIST_RE).try { |m| qualify.call(m[1]) } || [] of String
        implements = header.match(CLASS_IMPLEMENTS_RE).try { |m| qualify.call(m[1]) } || [] of String
        # An interface `extends` interfaces; a class extends one parent.
        interface = header.matches?(/\binterface\b/)
        parent = interface ? nil : extends.first?
        classes[namespace ? "#{namespace}\\#{name}" : name] = ClassDecl.new(members, parent, traits + extends + implements)
      end
      constants = ClassConstants.new(ValueScope.new(file, imports, namespace), classes)
      @source_cache_mutex.synchronize { @class_constants[file] = constants }
    end

    VAR_WRITE_RES  = {ASSIGNMENT_RE, FOREACH_BIND_RE, DESTRUCTURE_RE, MUTATING_CALL_RE, INC_DEC_RE, STATIC_VAR_RE}
    INC_DEC_RE     = /(?:\+\+|--)\s*\$(\w+)|\$(\w+)\s*(?:\+\+|--)/
    STATIC_VAR_RE  = /\bstatic\s+\$(\w+)/
    STATEMENT_OPEN = {';', '{', '}'}

    # The variable writes of `content` (see `VarTable`). Only read when a
    # prefix or a route path in it names a variable.
    # With `files`, always, and assignments in a `foreach` body count.
    private def variable_table(content : String, parser : Noir::PhpBlockParser, files : Bool = false) : VarTable
      return NO_VARS unless files || reads_route_variable?(content)
      masked = parser.lexer.masked
      code = masked.join
      return NO_VARS if code.matches?(files ? DYNAMIC_WRITES_RE : DYNAMIC_VARS_RE)
      writes = Hash(String, Array(VarWrite)).new { |h, k| h[k] = [] of VarWrite }
      poisoned = Set(String).new
      code.scan(REFERENCE_RE) { |m| poisoned << m[1] }
      code.scan(/\bglobal\s+([^;]*)/) { |m| m[1].scan(/\$(\w+)/) { |v| poisoned << v[1] } }
      plain = {} of Int32 => String
      code.scan(SCALAR_ASSIGN_RE) do |m|
        at = m.begin(0)
        next unless parser.path(at).reverse_each.take_while { |node| !node.code_unit? }.all? { |node| files && node.kind.foreach? }
        before = at - 1
        while before >= 0 && masked[before].whitespace?
          before -= 1
        end
        next unless before < 0 || STATEMENT_OPEN.includes?(masked[before]) || (before >= 4 && masked[(before - 4)..before].join == "<?php")
        stop = php_scan(masked, m.end(0), ";")
        next unless masked[stop]? == ';'
        plain[at] = parser.lexer.source(m.end(0)...stop).strip
      end
      VAR_WRITE_RES.each do |re|
        code.scan(re) do |m|
          names = re == DESTRUCTURE_RE ? m[1].scan(/\$(\w+)/).map(&.[1]) : [m[1]? || m[2]? || next]
          names << m[2] if re == FOREACH_BIND_RE && m[2]?
          names.each do |var|
            at = m.begin(0)
            unit = parser.path(at).reverse_each.find(&.code_unit?)
            writes[var] << VarWrite.new(at, unit, re == ASSIGNMENT_RE ? plain[at]? : nil)
          end
        end
      end
      writes.each_value(&.sort_by!(&.pos))
      VarTable.new(writes, poisoned, false)
    end

    # Whether a prefix or a route path argument in `content` reads a variable.
    private def reads_route_variable?(content : String) : Bool
      content.includes?('$') && (content.matches?(PREFIX_VAR_RE) || content.matches?(PATH_VAR_RE) || content.matches?(MCP_PATH_VAR_RE))
    end

    # Index of the first character of `stops` (or unmatched closer) at the
    # top level of `text` from `from`: strings and brackets are skipped whole.
    # `text` is a `String` or a lexer's masked `Array(Char)`.
    private def php_scan(text, from : Int32, stops : String) : Int32
      depth = 0
      i = from
      while i < text.size
        c = text[i]
        if c == '\'' || c == '"'
          i += 1
          while i < text.size && text[i] != c
            i += 1 if text[i] == '\\'
            i += 1
          end
        elsif depth == 0 && (stops.includes?(c) || c == ')' || c == ']' || c == '}')
          return i
        elsif c == '(' || c == '[' || c == '{'
          depth += 1
        elsif c == ')' || c == ']' || c == '}'
          depth -= 1
        end
        i += 1
      end
      i
    end

    GROUP_PREFIX_CALL_RE = /(?:->|::)prefix\s*\(/i
    GROUP_PREFIX_KEY_RE  = /['"]prefix['"]\s*=>/i

    # The prefix a `Route::…->group(` prelude (or a route's fluent chain)
    # applies: "" when it sets none, nil when it sets one that does not
    # evaluate. Laravel keeps the last `prefix(...)` call of a chain, else
    # the `'prefix' =>` option; its value is evaluated where it is written
    # (`scope.at` is where the prelude starts). An earlier call is not a
    # fallback, and neither is a literal fragment of the value.
    private def extract_group_prefix(prelude : String, scope : ValueScope) : String?
      {GROUP_PREFIX_CALL_RE, GROUP_PREFIX_KEY_RE}.each do |re|
        last = nil
        prelude.scan(re) do |m|
          stop = php_scan(prelude, m.end(0), ",;")
          last = {m.end(0), stop} unless re == GROUP_PREFIX_CALL_RE && prelude[stop]? != ')'
        end
        from, stop = last || next
        return eval_php_string(prelude[from...stop], scope.copy_with(at: scope.at + from))
      end
      ""
    end

    # What a group closure created at `at` in `scope`'s text sees on entry,
    # for each variable its `body` names: the `use` list's values (any
    # variable, for an arrow function), nil where not known.
    private def closure_captures(body : String, scope : ValueScope) : Hash(String, String?)
      return NO_CAPTURES unless reads_route_variable?(body)
      captured = {} of String => String?
      body.scan(/\$(\w+)/) { |m| captured[m[1]] = php_variable(m[1], scope, 0) unless captured.has_key?(m[1]) }
      captured
    end

    # The class around `pos` in a provider, as an FQCN: what `self::` names.
    private def enclosing_class(parser : Noir::PhpBlockParser, pos : Int32, namespace : String?) : String?
      name = parser.path(pos).reverse_each.find(&.kind.class?).try(&.name) || return
      namespace ? "#{namespace}\\#{name}" : name
    end
  end
end
