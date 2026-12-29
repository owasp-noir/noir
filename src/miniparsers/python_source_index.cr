require "string_pool"
require "./entry_point_syntax"
require "./python_route_extractor_ts"
require "./python_request_keys"
require "./extraction_result_cache"

module Noir
  # Each record owns its source text. Rows are zero-based like the decorator
  # and factory extractors. A call's parent indexes the closest enclosing call.
  class PythonSourceIndex
    alias TS = TreeSitter
    alias AST = EntryPointSyntax
    alias Node = LibTreeSitter::TSNode

    # The runtime searches its field-name table linearly. Resolve frequent
    # Python fields once from the linked grammar, without hard-coded IDs.
    {% for name in %w[attribute object function arguments left right value body parameters subscript] %}
      private FIELD_{{ name.upcase.id }} = TS.field_id(LibTreeSitter.tree_sitter_python, {{ name }})
    {% end %}

    enum Branch
      Always
      Conditional
      Inactive

      def under(condition : Bool?) : Branch
        return Inactive if inactive? || condition == false
        condition.nil? ? Conditional : self
      end
    end

    record Argument, text : String, keyword : String?, value : String, kind : String,
      literal : String?, strings : Array(String)?, reference : String?, elements : Array(String)?, start_byte : Int32 = 0
    record Call, callee : String, receiver : String, name : String, args : Array(Argument),
      row : Int32, end_row : Int32, start_byte : Int32, end_byte : Int32, parent : Int32?,
      binding : String?, scope : Int32?, definition_row : Int32?, column : Int32, container : String?, branch : Branch = Branch::Always do
      def keyword(name : String) : String?
        args.find(&.keyword.==(name)).try(&.value)
      end

      def self.argument(args : Array(Argument), position : Int32, keyword : String) : Argument?
        args.find(&.keyword.==(keyword)) || args[position]?.try { |arg| arg if arg.keyword.nil? }
      end

      def argument(position : Int32, keyword : String) : Argument?
        Call.argument(args, position, keyword)
      end

      def methods(keyword : String = "methods") : Array(String)
        arg = args.find(&.keyword.==(keyword)) || return [] of String
        if value = arg.literal
          return [value.upcase]
        end
        arg.strings.try(&.map(&.upcase).uniq!) || [] of String
      end

      def arguments : String
        args.join(", ", &.text)
      end
    end

    record WithCall, start_byte : Int32, name : String?, scope : Int32?, row : Int32, end_row : Int32
    getter with_calls : Array(WithCall) { Array(WithCall).new }

    record Field, name : String, type : String, default : String, scope : Int32?, row : Int32
    record Pair, key : String, value : String, scope : Int32?, row : Int32
    record Parameter, name : String, type : String, default : String
    record Read, receiver : String, key : String, scope : Int32?, row : Int32
    record Attribute, receiver : String, name : String, scope : Int32?, row : Int32, invoked : Bool

    # Functions and classes appear in the declaration arrays, scope lists
    # and row lookup tables. Keep a single declaration across these indexes.
    class Declaration
      getter name : String, row : Int32, end_row : Int32, scope : Int32?
      getter bases : Array(String), params : Array(Parameter), body : String, body_row : Int32, return_type : String

      getter? positional_only : Bool

      def initialize(@name, @row, @end_row, @scope, @bases, @params, @body, @body_row, @return_type, @positional_only = false)
      end

      def_equals_and_hash @name, @row, @end_row, @scope, @bases, @params, @body, @body_row, @return_type, @positional_only
    end

    # A write can be definite within its selected arm but conditional for
    # consumers resolving a route across the whole function.
    record Assignment, name : String, row : Int32, scope : Int32?, kind : String, value : String, targets : Array(String), receiver : String, literal : String?, strings : Array(String)?, conditional : Bool = false, choices : Tuple(String, String)? = nil, branch : Branch = Branch::Always, start_byte : Int32 = 0, conditional_in_arm : Bool = false
    record Import, name : String, target : String, row : Int32, scope : Int32?, branch : Branch = Branch::Always
    record Invalidation, names : Array(String), scope : Int32?, row : Int32, conditional : Bool, temporary : Bool = false, context : String? = nil

    # Reads and calls occur before an assignment binds its targets. Keeping
    # this small index avoids sorting or re-walking the tree for each request
    # accessor, and distinguishes statements on the same source line.
    enum EventKind
      Read
      KeyRead
      Assignment
      Mutation
      Call
      Attribute
      Invalidate
      Restore
      Definition
      SaveBinding
      JoinBinding
      SaveGroup
      JoinGroup
      Split
      Alternate
      Accumulate
      Revert
      Join
    end

    # Branch markers use the scope ID as their index, including module bodies.
    MODULE_SCOPE = Int32::MIN
    record Event, kind : EventKind, index : Int32
    getter events = [] of Event
    # Top-level handlers can reuse the module's event stream. Keep the
    # offsets separate so declarations without events need no extra storage.
    @function_events : Hash(Int32, Tuple(Int32, Int32))?

    def event_slice : Slice(Event)
      Slice.new(@events.to_unsafe, @events.size, read_only: true)
    end

    def function_events(row : Int32) : Slice(Event)?
      start, count = @function_events.try(&.[row]?) || return
      # Completed indexes never grow. Keep the shared event storage read-only.
      event_slice[start, count]
    end

    getter write_groups : Array(Array(Int32))?

    # Handler-only indexes rarely contain declarations, pairs or integer
    # indices. Materialize optional tables on their first use.
    getter decorators : Hash(Int32, Array(String)) { Hash(Int32, Array(String)).new }
    # Keep bare decorators separate from calls, including when both forms
    # of the same decorator are stacked on one function.
    getter bare_decorators : Hash(Int32, Array(String)) { Hash(Int32, Array(String)).new }
    getter fields : Array(Field) { Array(Field).new }
    getter pairs : Array(Pair) { Array(Pair).new }
    getter? main_guard = false
    getter indices : Array(Read) { Array(Read).new }
    getter reads = [] of Read
    getter attributes = [] of Attribute
    getter class_rows = {} of Int32 => Declaration
    getter methods_by_scope : Hash(Int32, Array(Declaration)) { Hash(Int32, Array(Declaration)).new }
    getter function_rows = {} of Int32 => Declaration
    # Expressions have lexical scopes too, but are not named route handlers.
    # Negative IDs avoid collisions with source rows, including same-line lambdas.
    @lexical_scopes : Hash(Int32, Declaration)?
    getter calls = [] of Call
    # A single, unconditional return can identify the nested function
    # produced by a factory even when many factories use the same name.
    getter returned_values : Hash(Int32, String) { Hash(Int32, String).new }
    @returned_calls = {} of Int32 => Int32?

    # A forwarding function must have one unconditional return whose
    # expression is itself a call. Nested functions have their own scope.
    def returned_call(scope : Int32) : Call?
      @returned_calls[scope]?.try { |index| @calls[index]? }
    end

    getter classes = [] of Declaration
    getter functions = [] of Declaration
    getter assignments = [] of Assignment
    getter imports = [] of Import
    @invalidations : Array(Invalidation)?
    # A literal += still invalidates the binding for non-string consumers.
    getter string_appends : Hash(Int32, String)?
    # Most small handlers bind just one local. Allocate a set only when
    # a second distinct name needs to be tracked in the same scope.
    private alias Locals = Tuple(String) | Set(String)
    @local_names : Hash(Int32, Locals)?
    @external_names : Hash(Int32, Set(String))?
    @assignment_evaluation_scopes : Hash(Int32, Int32)?

    # Store alternatives only for conditional mapping expressions. Read
    # positions are nonnegative, assignment positions use their complement.
    # Other consumers still get the original receiver and callee spelling.
    getter mapping_options : Hash(Int32, Array(String))?

    # Keep unresolved key names out of reads, which other adapters consume
    # as literal keys. Allocate auxiliary tables only for matching syntax.
    getter key_reads : Array(Read)?
    getter loop_keys : Hash(Int32, Array(String))?
    record Element, receiver : String, literal : String?
    getter unpackings : Hash(Int32, Array(Element))?
    record KeyWrite, owner : String, key : String
    getter key_writes : Hash(Int32, KeyWrite)?
    record Mutation, owner : String, scope : Int32?, operation : String, keys : Array(String), source : String?
    getter mutations : Array(Mutation)?
    # A deletion can invalidate a sequence even when the index is dynamic
    # or numeric and the string-key mutation tracker has no key to record.
    getter subscript_deletions : Array(Tuple(String, Int32?, Int32))?
    record Construction, constructor : String?, positional : Bool, overrides : Array(String)
    getter constructions : Hash(Int32, Construction)?

    def assignment_evaluation_scope(index : Int32) : Int32?
      @assignment_evaluation_scopes.try(&.[index]?)
    end

    def invalidations : Array(Invalidation)
      @invalidations ||= [] of Invalidation
    end

    # Programmatic route registration can look up hundreds of handlers in
    # the same module. Preserve the first declaration in source order and
    # ignore definition-like text inside comments and strings.
    @first_function_rows : Hash(String, Int32)?

    def first_function_row(name : String) : Int32?
      rows = @first_function_rows || @@mutex.synchronize do
        @first_function_rows ||= begin
          table = Hash(String, Int32).new(initial_capacity: @functions.size)
          @functions.each { |fn| table[fn.name] ||= fn.row }
          table
        end
      end
      rows[name]?
    end

    def scope_declaration(scope : Int32?) : Declaration?
      scope.try { |id| @function_rows[id]? || @class_rows[id]? || @lexical_scopes.try(&.[id]?) }
    end

    # Comprehensions execute within their enclosing function; lambdas and
    # named functions introduce a different callable execution context.
    def non_comprehension_scope(scope : Int32?) : Int32?
      while scope && (owner = @lexical_scopes.try(&.[scope]?)) && owner.name == "<comprehension>"
        scope = owner.scope
      end
      scope
    end

    # Build once, only for consumers doing lexical data flow. A future write
    # makes a name local throughout a function, except global/nonlocal names.
    def local_names(scope : Int32) : Locals?
      names = @local_names || @@mutex.synchronize { @local_names ||= build_local_names }
      names[scope]?
    end

    private def build_local_names : Hash(Int32, Locals)
      table = {} of Int32 => Locals
      {@assignments, @imports, @functions, @classes}.each do |records|
        records.each do |record|
          owner = record.scope || next
          case record
          when Assignment
            if record.targets.empty?
              add_local_name(table, owner, record.name)
            else
              record.targets.each { |name| add_local_name(table, owner, name) }
            end
          else
            add_local_name(table, owner, record.name)
          end
        end
      end
      @invalidations.try &.each do |record|
        owner = record.scope || next
        record.names.each { |name| add_local_name(table, owner, name) }
      end
      table
    end

    private def add_local_name(table, scope, name) : Nil
      return if name.includes?('.') || name.includes?('[') || @external_names.try(&.[scope]?).try(&.includes?(name))
      case names = table[scope]?
      when Set
        names << name
      when Tuple
        table[scope] = Set{names.first, name} unless names.first == name
      else
        table[scope] = {name}
      end
    end

    # A signed row identifies a runtime test and which arm led to
    # this statement. An elif also needs every preceding test to fail.
    private record Decision, start : Int32, body : Int32, last : Int32, finish : Int32
    @decisions = [] of Decision

    def branch_path(row : Int32) : Array(Int32)
      @decisions.compact_map do |test|
        next unless test.body <= row <= test.finish
        row <= test.last ? test.start : -test.start
      end
    end

    # Do not use an earlier collection after a mutation, alias or escape.
    def collection_binding(name, scope, row) : Assignment?
      binding = visible_binding(name, scope, row)
      return unless binding.is_a?(Assignment) && binding.scope == scope
      return if binding.conditional
      return if attributes.any? { |a| a.scope == scope && a.receiver == name && binding.row <= a.row <= row }
      return if assignments.any? { |a| a.scope == scope && binding.row <= a.row <= row && (a.name.starts_with?("#{name}[") || a.value == name) }
      return if calls.any? { |c| c.scope == scope && binding.row <= c.row < row && c.args.any?(&.value.==(name)) }
      binding
    end

    # Resolve qualified names and import aliases at their use site.
    def import_target(reference : String, scope : Int32?, row : Int32) : String?
      unless reference.includes?('.')
        binding = visible_binding(reference, scope, row)
        return binding.target if binding.is_a?(Import) && binding.branch.always?
        return
      end
      head, _, tail = reference.partition('.')
      binding = visible_binding(head, scope, row)
      return unless binding.is_a?(Import) && binding.branch.always?
      tail.empty? ? binding.target : "#{binding.target}.#{tail}"
    end

    # Resolve every possible callee in a single conditional expression,
    # including a name assigned by an earlier inline if/else. Never mix a
    # partially resolved branch with the known branch.
    def imported_callees(expression : String, scope : Int32?, row : Int32) : Array(String)?
      return if expression.bytesize > 4096
      names = [] of String
      TS.parse_python(expression) do |root|
        statement = TS.first_named_arg(root) || next
        node = TS.first_named_arg(statement) || next
        nodes = [node]
        if TS.python_node_type(node) == "conditional_expression"
          parts = [] of Node
          TS.each_named_arg(node) { |part| parts << part }
          next unless parts.size == 3
          nodes = [parts.first, parts.last]
        end
        nodes.each do |item|
          return unless TS.python_node_type(item) == "call"
          name = AST.field_text(item, "function", expression)
          if target = import_target(name, scope, row)
            names << target
          elsif (binding = visible_binding(name, scope, row)).is_a?(Assignment) && !binding.conditional && (choices = binding.choices)
            choices.each { |choice| names << (import_target(choice, binding.scope, binding.row) || return) }
          else
            return
          end
        end
      end
      names.uniq! unless names.empty?
    end

    def module_binds?(name : String) : Bool
      each_binding(nil, name) do |record|
        next if record.is_a?(Assignment) && record.branch.inactive?
        return true
      end
      !!@invalidations.try(&.any? { |entry| !entry.scope && entry.names.includes?(name) })
    end

    # Read module writes in execution order. A later unconditional assignment
    # can replace an import. Never keep a value across an uncertain write.
    def request_key_strings(module_name : String? = nil) : Hash(String, String)
      values = {} of String => String
      values["__name__"] = module_name if module_name
      lookup = PythonRequestKeys::Lookup.new { |name| values[name]? }
      @events.each do |event|
        case event.kind
        when .assignment?
          write = @assignments[event.index]
          next if write.scope
          write.targets.each { |name| values.delete(name) }
          next unless write.targets.empty? && write.name.matches?(/\A\w+\z/)
          value = nil
          if !write.conditional && write.branch.always?
            value = write.literal
            if !value && PythonRequestKeys.expression?(write.kind) && (write.kind != "call" || write.value.includes?(".join"))
              value = PythonRequestKeys.resolve(write.value, lookup)
            end
          end
          if value && value.bytesize <= PythonRequestKeys::MAX_SIZE
            values[write.name] = value
          else
            values.delete(write.name)
          end
        when .invalidate?
          change = invalidations[event.index]
          next if change.scope
          suffix = @string_appends.try(&.[event.index]?)
          change.names.each do |name|
            previous = values.delete(name)
            if previous && suffix && previous.bytesize + suffix.bytesize <= PythonRequestKeys::MAX_SIZE
              values[name] = previous + suffix
            end
          end
        when .definition?
          decl = scope_declaration(event.index)
          values.delete(decl.name) if decl && !decl.scope
        end
      end
      values
    end

    # A handler can run long after module initialization. Only trust a
    # unique unconditional binding, regardless of the handler's source row.
    def unique_module_binding(name : String)
      result = nil.as(VisibleBinding?)
      each_binding(nil, name) do |record|
        # A dead module assignment cannot replace an imported helper.
        next if record.is_a?(Assignment) && record.branch.inactive?
        return if result
        return if record.is_a?(Assignment | Import) && !record.branch.always?
        return if record.is_a?(Assignment) && record.conditional
        result = record
      end
      return unless result
      # The import statement itself emits one invalidation for its names.
      remaining = result.is_a?(Import) ? 1 : 0
      @invalidations.try &.each do |entry|
        next unless entry.scope.nil? && entry.names.includes?(name)
        return if remaining == 0 || entry.conditional
        remaining -= 1
      end
      result
    end

    # Resolve only a direct literal or a definite assignment at this call.
    # A call expression can have a reference too, but its result is unknown.
    def string_argument(arg : Argument, call : Call) : String?
      return arg.literal if arg.literal
      return unless arg.kind == "identifier"
      value = visible_binding(arg.value, call.scope, call.row)
      value.literal if value.is_a?(Assignment) && !value.conditional
    end

    # Calls are visited outside-in, but comprehensions need not be in source
    # order. Keep the outermost call at each offset and avoid copying Call records.
    private getter call_positions : Hash(Int32, Int32) do
      positions = Hash(Int32, Int32).new(initial_capacity: @calls.size)
      @calls.each_with_index { |call, i| positions[call.start_byte] ||= i }
      positions
    end

    def call_at_byte(offset : Int32) : Call?
      call_positions[offset]?.try { |i| @calls[i] }
    end

    # Resolve a read at its evaluation site. A later local write makes
    # the name local throughout a function, even before its first write.
    # An uncertain value blocks fallback to a different namespace.
    def visible_binding(name : String, scope : Int32?, row : Int32)
      loop do
        owner = scope_declaration(scope)
        local = false
        latest = nil
        each_binding(scope, name) do |record|
          local = true
          next if record.row >= row || (latest && latest.row > record.row)
          next if record.is_a?(Assignment | Import) && record.branch.inactive?
          next if @decisions.any? { |test| opposite_arms?(test, record.row, row) }
          latest = record
        end
        if latest
          return :unknown unless @decisions.all? { |test| visible_arm?(test, latest.row, row) }
          return latest
        end
        return unless owner
        return :unknown if local || owner.params.any? { |param| param.name.lstrip('*') == name }
        scope = owner.scope
        # A class namespace is not a closure for its methods. An unqualified
        # name there (e.g. create) can still name a module-level import.
        while scope && (outer = @class_rows[scope]?)
          scope = outer.scope
        end
      end
    end

    private alias VisibleBinding = Assignment | Import | Declaration

    private enum BindingKind
      Assignment
      Import
      Function
      Class
    end

    # Store small offsets into the owned record arrays rather than copying
    # the large assignment union into every hash entry. Most names bind once.
    private record BindingSite, kind : BindingKind, index : Int32
    private alias BindingTable = Hash(String, BindingSite)
    @binding_sites : Hash(Int32?, BindingTable)?
    @binding_duplicates : Hash(Tuple(Int32?, String), Array(BindingSite))?

    private def binding_sites
      @binding_sites || @@mutex.synchronize do
        @binding_sites ||= begin
          counts = Hash(Int32?, Int32).new(0)
          {@assignments, @imports, @functions, @classes}.each do |records|
            records.each { |record| counts[record.scope] += 1 }
          end
          table = Hash(Int32?, BindingTable).new(initial_capacity: counts.size)
          counts.each { |scope, count| table[scope] = BindingTable.new(initial_capacity: count) }
          @assignments.each_with_index { |record, i| add_site(table, record, BindingKind::Assignment, i) }
          @imports.each_with_index { |record, i| add_site(table, record, BindingKind::Import, i) }
          @functions.each_with_index { |record, i| add_site(table, record, BindingKind::Function, i) }
          @classes.each_with_index { |record, i| add_site(table, record, BindingKind::Class, i) }
          table
        end
      end
    end

    private def add_site(table, record, kind, index) : Nil
      bucket = table[record.scope]
      site = BindingSite.new(kind, index)
      if previous = bucket[record.name]?
        duplicates = @binding_duplicates ||= {} of Tuple(Int32?, String) => Array(BindingSite)
        (duplicates[{record.scope, record.name}] ||= [previous]) << site
      else
        bucket[record.name] = site
      end
    end

    private def binding_record(site : BindingSite) : VisibleBinding
      case site.kind
      when .assignment? then @assignments[site.index]
      when .import?     then @imports[site.index]
      when .function?   then @functions[site.index]
      else                   @classes[site.index]
      end
    end

    private def each_binding(scope : Int32?, name : String, & : VisibleBinding ->) : Nil
      # Tiny handlers rarely need repeated symbol resolution. Keep their
      # existing arrays and avoid retaining an unnecessary per-source table.
      if @assignments.size + @imports.size + @functions.size + @classes.size < 32
        {@assignments, @imports, @functions, @classes}.each do |records|
          records.each { |record| yield record if record.scope == scope && record.name == name }
        end
      else
        table = binding_sites
        if sites = @binding_duplicates.try(&.[{scope, name}]?)
          sites.each { |site| yield binding_record(site) }
        elsif site = table[scope]?.try(&.[name]?)
          yield binding_record(site)
        end
      end
    end

    private def arm(test : Decision, row : Int32) : Int32
      return 0 unless test.body <= row <= test.finish
      row <= test.last ? 1 : -1
    end

    private def opposite_arms?(test : Decision, candidate : Int32, row : Int32) : Bool
      before = arm(test, candidate)
      current = arm(test, row)
      before != 0 && current != 0 && before != current
    end

    private def visible_arm?(test : Decision, candidate : Int32, row : Int32) : Bool
      before = arm(test, candidate)
      before == 0 || before == arm(test, row)
    end

    @@cache = Hash(UInt64, PythonSourceIndex).new
    @@mutex = Mutex.new

    ExtractionResultCache.register_clearer do
      @@mutex.synchronize { @@cache.clear }
    end

    def self.parse(source : String) : PythonSourceIndex
      key = ExtractionResultCache.source_fingerprint(source)
      ExtractionResultCache.fetch(@@cache, key, @@mutex) { new(source) }
    end

    def self.string_mapping(source : String, name : String) : Array(Tuple(String, String))
      pairs = [] of Tuple(String, String)
      TS.parse_python(source) do |root|
        TS.walk(root) do |node|
          next unless TS.python_node_type(node) == "assignment" && AST.field_text(node, "left", source) == name
          value = TS.field(node, FIELD_RIGHT) || next
          next unless TS.python_node_type(value) == "dictionary"
          TS.each_named_arg(value) do |pair|
            key = TS.field(pair, "key") || next
            item = TS.field(pair, FIELD_VALUE) || next
            left = TreeSitterPythonRouteExtractor.string_literal(key, source) || next
            right = TreeSitterPythonRouteExtractor.string_literal(item, source) || next
            pairs << {left, right}
          end
        end
      end
      pairs
    end

    # Share short, repeated call and receiver names while indexing a large
    # module. Discard the pool before publishing the immutable index.
    @names : StringPool?

    def initialize(source : String)
      @names = StringPool.new if source.bytesize >= 4096
      TS.parse_python(source) { |root| visit(root, source, nil, nil, false) }
      @names = nil
    end

    private def name_text(node : Node, source : String) : String
      pool = @names || return TS.node_text(node, source)
      start = LibTreeSitter.ts_node_start_byte(node).to_i
      length = LibTreeSitter.ts_node_end_byte(node).to_i - start
      return source.byte_slice(start, length) if length > 64 || pool.size >= 2048
      pool.get(source.to_slice[start, length])
    end

    # A guard around a function controls whether it is defined, but its
    # straight-line assignments and returns are definite when it is called.
    @guarded_scope : Int32?

    # True means no path reaches the next statement of this block.
    private def visit(node : Node, source : String, scope : Int32?, parent : Int32?, decorator : Bool, container : String? = nil, conditional : Bool = false,
                      outer : Node? = nil, outer_kind : String? = nil, branch : Branch = Branch::Always) : Bool
      # A bare return is a leaf, but still rules out a unique return
      # value. Skip type lookups for identifiers and string fragments.
      if LibTreeSitter.ts_node_named_child_count(node) == 0
        return false if branch.inactive? || !outer_kind.in?("block", "module")
        leaf = TS.python_node_type(node)
        if scope && leaf == "return_statement"
          @returned_values.try(&.delete(scope))
          @returned_calls[scope] = nil
        end
        return leaf.in?("return_statement", "raise_statement", "break_statement", "continue_statement")
      end
      kind = TS.python_node_type(node)
      assignment_index = nil.as(Int32?)
      mutation = nil.as(Mutation?)
      invalidated_names = nil.as(Array(String)?)
      special_children = false
      enclosing_scope = scope
      enclosing_conditional = conditional
      conditional = true if kind.in?("for_statement", "while_statement", "try_statement", "match_statement")
      case kind
      when "global_statement", "nonlocal_statement"
        if scope
          names = (@external_names ||= {} of Int32 => Set(String))[scope] ||= Set(String).new
          TS.each_named_arg(node) { |name| names << TS.node_text(name, source) }
        end
      when "class_definition", "function_definition"
        special_children = true
        conditional = false
        decl = declaration(node, source, scope)
        if kind == "class_definition"
          @classes << decl
          @class_rows[decl.row] = decl
        else
          @functions << decl
          (methods_by_scope[scope] ||= [] of Declaration) << decl if scope
          @function_rows[decl.row] = decl
        end
        scope = decl.row
      when "lambda"
        special_children = true
        scopes = @lexical_scopes ||= {} of Int32 => Declaration
        decl = declaration(node, source, scope, -scopes.size - 1)
        scopes[decl.row] = decl
        scope = decl.row
      when "decorator"
        decorator = true
        if (parent_def = TS.parent(node)) && (definition = TS.field(parent_def, "definition")) && (expr = TS.first_named_arg(node))
          callee = TS.field(expr, FIELD_FUNCTION)
          ref = TS.node_text(callee || expr, source)
          row = TS.node_start_row(definition)
          (decorators[row] ||= [] of String) << ref
          (bare_decorators[row] ||= [] of String) << ref unless callee || branch.inactive?
        end
      when "import_from_statement", "import_statement"
        first_import = @imports.size
        collect_imports(node, source, scope, branch)
        invalidate(@imports.skip(first_import).map(&.name), scope, node, conditional, branch)
        return false
      when "augmented_assignment"
        invalidated_names = TS.field(node, FIELD_LEFT).try { |left| binding_names(left, source) }
      when "delete_statement"
        invalidated_names = binding_names(node, source)
        unless branch.inactive?
          TS.each_named_arg(node) { |target| record_subscript_deletion(target, source, scope) }
        end
        if !conditional && !branch.inactive? && TS.named_arg_count(node) == 1 && (deleted = TS.first_named_arg(node)) &&
           TS.python_node_type(deleted) == "subscript" && (write = key_write(deleted, source))
          mutation = Mutation.new(write.owner, scope, "delete", [write.key], nil)
        end
      when "with_item"
        if value = TS.field(node, FIELD_VALUE)
          alias_node = TS.field(value, "alias")
          manager_node = alias_node ? TS.first_named_arg(value) : value
          if manager_node && TS.python_node_type(manager_node) == "call" && !branch.inactive? &&
             outer && (statement = TS.parent(outer))
            name = alias_node.try { |part| TS.node_text(part, source) }
            with_calls << WithCall.new(LibTreeSitter.ts_node_start_byte(manager_node).to_i, name, scope, TS.node_start_row(manager_node), TS.node_end_row(statement))
          end
          if alias_node
            invalidated_names = binding_names(alias_node, source)
            if TS.first_named_arg(alias_node).try { |arg| TS.python_node_type(arg) == "identifier" } &&
               (manager = TS.first_named_arg(value))
              context = receiver_text(manager, source)
            end
          end
        end
      when "if_statement"
        special_children = true
        if condition = TS.field(node, "condition")
          condition = unwrap(condition)
          if TS.python_node_type(condition) == "comparison_operator" && AST.field_text(condition, "operators", source) == "=="
            parts = [] of Node
            TS.each_named_arg(condition) { |part| parts << part }
            if parts.size == 2 && TS.node_text(parts.first, source) == "__name__" &&
               TreeSitterPythonRouteExtractor.string_literal(parts.last, source) == "__main__"
              @main_guard = true
            end
          end
        end
      when "string"
        # Plain strings cannot contain reads. Prefixed strings still need
        # traversal for interpolation, including raw formatted strings.
        first_byte = source.byte_at(LibTreeSitter.ts_node_start_byte(node).to_i)
        return false if first_byte == '"'.ord || first_byte == '\''.ord
      when "attribute"
        if object = TS.field(node, FIELD_OBJECT)
          invoked = outer && outer_kind == "call" && TS.field(outer, FIELD_FUNCTION).try(&.id) == node.id
          # The enclosing call already owns the canonical receiver and name.
          if invoked && parent
            call = @calls[parent]
            @attributes << Attribute.new(call.receiver, call.name, scope, TS.node_start_row(node), true)
          else
            @attributes << Attribute.new(receiver_text(object, source), TS.field(node, FIELD_ATTRIBUTE).try { |part| name_text(part, source) }.to_s, scope, TS.node_start_row(node), !!invoked)
          end
          if !branch.inactive? && read_context?(node, outer, outer_kind)
            @events << Event.new(EventKind::Attribute, @attributes.size - 1)
          end
          # Both children of a simple dotted name are leaves.
          return false if TS.python_node_type(object) == "identifier" && LibTreeSitter.ts_node_named_child_count(node) == 2
        end
      when "comparison_operator"
        if AST.field_text(node, "operators", source).in?("in", "not in")
          parts = [] of Node
          TS.each_named_arg(node) { |part| parts << part }
          if parts.size == 2 && (key = read_key(parts.first, source))
            site = read_site(key.literal)
            add_read(membership_receiver(parts.last, source, site), key.value, scope, node, branch, key.literal)
          end
        end
      when "subscript"
        if (object = TS.field(node, FIELD_VALUE)) && (key = TS.field(node, FIELD_SUBSCRIPT)) && single_subscript?(node)
          if (index_key = read_key(key, source)) && read_context?(node, outer, outer_kind)
            receiver = mapping_receiver(object, source, read_site(index_key.literal))
            add_read(receiver, index_key.value, scope, node, branch, index_key.literal)
          elsif TS.python_node_type(key) == "integer" && read_context?(node, outer, outer_kind)
            indices << Read.new(receiver_text(object, source), TS.node_text(key, source), scope, TS.node_start_row(node))
          end
        end
      when "pair"
        if key_node = TS.field(node, "key")
          if literal = TreeSitterPythonRouteExtractor.string_literal(key_node, source)
            pairs << Pair.new(literal, AST.field_text(node, "value", source), scope, TS.node_start_row(node))
          end
        end
      when "return_statement"
        if scope && !branch.inactive?
          value = TS.first_named_arg(node).try { |expr| unwrap(expr) }
          certain = !conditional && @guarded_scope != scope && !@returned_calls.has_key?(scope)
          if certain && value && TS.python_node_type(value).in?("identifier", "set", "attribute", "list", "tuple", "subscript")
            returned_values[scope] = TS.node_text(value, source)
          else
            @returned_values.try(&.delete(scope))
          end
          # Calls are indexed in preorder, so the direct call is next.
          @returned_calls[scope] = if certain && value && TS.python_node_type(value) == "call"
                                     @calls.size
                                   end
        end
      when "assignment", "named_expression"
        named = kind == "named_expression"
        # A comprehension walrus binds outside, but evaluates its RHS locally.
        target_scope = named ? non_comprehension_scope(scope) : scope
        lhs = AST.field_text(node, named ? "name" : "left", source)
        if type = TS.field(node, "type")
          fields << Field.new(lhs, TS.node_text(type, source), AST.field_text(node, "right", source), scope, TS.node_start_row(node))
        end
        if right = TS.field(node, named ? "value" : "right")
          value = unwrap(right)
          # `first = second = request.args` binds both names to the same
          # value. The inner assignment is visited before the outer binding.
          32.times do
            break unless TS.python_node_type(value) == "assignment"
            value = unwrap(TS.field(value, FIELD_RIGHT) || break)
          end
          value_kind = TS.python_node_type(value)
          container = lhs if value_kind.in?("list", "tuple", "set")
          targets = [] of String
          if !named && (left = TS.field(node, FIELD_LEFT)) && TS.python_node_type(left).in?("pattern_list", "tuple_pattern", "list_pattern")
            targets = binding_names(left, source)
            record_unpacking(left, value, value_kind, targets, source)
          elsif left && TS.python_node_type(left) == "subscript"
            if write = key_write(left, source)
              (@key_writes ||= {} of Int32 => KeyWrite)[@assignments.size] = write
            end
          end
          strings = nil.as(Array(String)?)
          if value_kind.in?("list", "tuple", "set")
            literals = [] of String
            TS.each_named_arg(value) do |item|
              TreeSitterPythonRouteExtractor.string_literal(item, source).try { |text| literals << text }
            end
            strings = literals
          end
          text = name_text(value, source)
          literal = TreeSitterPythonRouteExtractor.string_literal(value, source) if value_kind.in?("string", "concatenated_string")
          if value_kind == "conditional_expression"
            parts = [] of Node
            TS.each_named_arg(value) { |part| parts << unwrap(part) }
            if parts.size == 3 && literal_condition(parts[1], source).nil?
              choices = {receiver_text(parts[0], source), receiver_text(parts[2], source)}
            end
          end
          @assignments << Assignment.new(lhs, TS.node_start_row(node), target_scope, value_kind, text,
            targets, mapping_receiver(value, source, ~@assignments.size, value_kind, text), literal, strings,
            conditional || (branch.conditional? && @guarded_scope == scope), choices, branch, LibTreeSitter.ts_node_start_byte(value).to_i, conditional)
          assignment_index = @assignments.size - 1
          if scope && target_scope != scope
            (@assignment_evaluation_scopes ||= {} of Int32 => Int32)[assignment_index] = scope
          end
        end
      when "call"
        if function = TS.field(node, FIELD_FUNCTION)
          callee = name_text(function, source)
          name = TS.field(function, FIELD_ATTRIBUTE).try { |part| name_text(part, source) } || callee
          arguments = TS.field(node, FIELD_ARGUMENTS)
          capacity = arguments ? LibTreeSitter.ts_node_named_child_count(arguments).to_i : 0
          args = Array(Argument).new(capacity)
          if arguments
            TS.each_named_child(arguments) do |arg|
              arg_kind = TS.python_node_type(arg)
              args << argument(arg, source, arg_kind) unless arg_kind == "comment"
            end
          end
          if name.in?("get", "getlist", "getall", "getone", "pop", "setdefault", "__getitem__", "__contains__")
            arg = Call.argument(args, 0, "key")
            key_value = arg.try(&.literal) || (arg.value if arg && PythonRequestKeys.expression?(arg.kind))
          end
          receiver = TS.field(function, FIELD_OBJECT).try do |object|
            key_value ? mapping_receiver(object, source, read_site(!!arg.try(&.literal))) : receiver_text(object, source)
          end.to_s
          call = Call.new(callee, receiver, name, args, TS.node_start_row(node), TS.node_end_row(node),
            LibTreeSitter.ts_node_start_byte(node).to_i, LibTreeSitter.ts_node_end_byte(node).to_i,
            parent, binding(node, source, outer, outer_kind), scope, definition_row(node, decorator), LibTreeSitter.ts_node_start_point(node).column.to_i, container, branch)
          add_read(receiver, key_value, scope, node, branch, !!arg.try(&.literal)) if key_value
          if !conditional && !branch.inactive? && name.in?("update", "clear") &&
             TS.field(function, FIELD_OBJECT).try { |owner| TS.python_node_type(owner) == "identifier" }
            mutation = mapping_mutation(call, arguments, source)
          end
          parent = @calls.size
          @calls << call
          @events << Event.new(EventKind::Call, parent) unless branch.inactive?
        end
      when "block", "module", "else_clause", "while_statement", "list_comprehension", "dictionary_comprehension", "set_comprehension", "generator_expression",
           "for_statement", "except_clause", "with_statement", "boolean_operator", "conditional_expression"
        special_children = true
      end
      # Most nodes use ordinary child order. Mark exceptions above instead
      # of comparing every call/attribute against every control-flow kind.
      if !special_children
        TS.each_named_child(node) { |child| visit(child, source, scope, parent, decorator, container, conditional, node, kind, branch) }
      elsif kind.in?("block", "module", "else_clause")
        # Record even dead writes for Python lexical scoping. Only events
        # and runtime bindings become inactive after an unconditional exit.
        exited = false
        TS.each_named_child(node) do |child|
          if visit(child, source, scope, parent, decorator, container, conditional, node, kind, branch)
            exited = true
            branch = Branch::Inactive
          end
        end
        return exited
      elsif kind == "while_statement"
        test = TS.field(node, "condition").try { |guard| literal_condition(guard, source) }
        TS.each_named_child(node) do |child|
          case TS.python_node_type(child)
          when "block"
            visit(child, source, scope, parent, decorator, container, true, node, kind, branch.under(test))
          when "else_clause"
            visit(child, source, scope, parent, decorator, container, enclosing_conditional || test.nil?, node, kind,
              test == true ? Branch::Inactive : branch)
          else
            visit(child, source, scope, parent, decorator, container, enclosing_conditional, node, kind, branch)
          end
        end
      elsif kind.in?("function_definition", "class_definition", "lambda")
        start = @events.size
        body = TS.field(node, FIELD_BODY)
        TS.each_named_child(node) do |child|
          # Defaults, annotations and class bases are evaluated where the
          # declaration is defined. Only its body introduces the new scope.
          in_body = body.try(&.id) == child.id
          # The module retains the signature events. A handler slice
          # starts after them, when the request argument is in scope.
          start = @events.size if in_body
          visit(child, source, in_body ? scope : enclosing_scope, parent, decorator, container,
            in_body ? conditional : enclosing_conditional, node, kind, branch)
        end
        if kind != "lambda" && !enclosing_conditional && !branch.inactive? && scope
          if kind == "function_definition" && !enclosing_scope && branch.always?
            (@function_events ||= {} of Int32 => Tuple(Int32, Int32))[scope] = {start, @events.size - start}
          end
          @events << Event.new(EventKind::Definition, scope)
        end
      elsif kind.in?("list_comprehension", "dictionary_comprehension", "set_comprehension", "generator_expression")
        body = TS.field(node, FIELD_BODY)
        params = [] of Parameter
        children = [] of Node
        TS.each_named_child(node) do |child|
          next if child.id == body.try(&.id)
          children << child
          if TS.python_node_type(child) == "for_in_clause" && (left = TS.field(child, FIELD_LEFT))
            binding_names(left, source).each { |bound_name| params << Parameter.new(bound_name, "", "") }
          end
        end
        scopes = @lexical_scopes ||= {} of Int32 => Declaration
        id = -scopes.size - 1
        scopes[id] = Declaration.new("<comprehension>", id, TS.node_end_row(node), scope,
          [] of String, params, "", TS.node_start_row(node), "")
        first = true
        children.each do |child|
          if TS.python_node_type(child) == "for_in_clause"
            if right = TS.field(child, FIELD_RIGHT)
              visit(right, source, first ? scope : id, parent, decorator, container, conditional, child, "for_in_clause", branch)
            end
            if left = TS.field(child, FIELD_LEFT)
              visit(left, source, id, parent, decorator, container, true, child, "for_in_clause", branch)
            end
            first = false
          else
            visit(child, source, id, parent, decorator, container, true, node, kind, branch)
          end
        end
        visit(body, source, id, parent, decorator, container, true, node, kind, branch) if body
      elsif kind == "for_statement"
        # Iterables are evaluated before rebinding targets. Inside the loop
        # the targets hide old mappings; outside, zero iterations are possible.
        left = TS.field(node, FIELD_LEFT)
        right = TS.field(node, FIELD_RIGHT)
        visit(right, source, scope, parent, decorator, container, enclosing_conditional, node, kind, branch) if right
        visit(left, source, scope, parent, decorator, container, conditional, node, kind, branch) if left
        invalidation = left.try { |target| invalidate(binding_names(target, source), scope, node, false, branch, temporary: true) }
        if invalidation && left && right && TS.python_node_type(left) == "identifier"
          record_loop_keys(invalidation, unwrap(right), source)
        end
        loop_restored = false
        TS.each_named_child(node) do |child|
          next if child.id == left.try(&.id) || child.id == right.try(&.id)
          if TS.python_node_type(child) == "else_clause" && invalidation
            @events << Event.new(EventKind::Restore, invalidation)
            loop_restored = true
          end
          visit(child, source, scope, parent, decorator, container, conditional, node, kind, branch)
        end
        @events << Event.new(EventKind::Restore, invalidation) if invalidation && !loop_restored
      elsif kind == "except_clause"
        value = TS.field(node, FIELD_VALUE)
        visit(value, source, scope, parent, decorator, container, conditional, node, kind, branch) if value
        names = value.try { |item| TS.field(item, "alias").try { |target| binding_names(target, source) } }
        invalidation = names.try { |bound_names| invalidate(bound_names, scope, node, false, branch, temporary: true) }
        TS.each_named_child(node) do |child|
          next if child.id == value.try(&.id)
          visit(child, source, scope, parent, decorator, container, conditional, node, kind, branch)
        end
        @events << Event.new(EventKind::Restore, invalidation) if invalidation
      elsif kind == "with_statement"
        restores = [] of Int32
        TS.each_named_child(node) do |child|
          first = invalidations.size
          visit(child, source, scope, parent, decorator, container, conditional, node, kind, branch)
          if conditional && TS.python_node_type(child) == "with_clause"
            (first...invalidations.size).each do |i|
              restores << i if invalidations[i].temporary && invalidations[i].scope == scope
            end
          end
        end
        restores.each { |i| @events << Event.new(EventKind::Restore, i) }
      elsif kind == "if_statement"
        # Keep one accumulated result for the whole chain, even for hundreds
        # of elif clauses. The next condition sees only the unmatched path.
        first_event = @events.size
        writes = binding_count
        previous_guard = @guarded_scope
        finish = TS.node_end_row(node)
        remaining, pending, exited = visit_arm(node, source, scope, parent, decorator, container, conditional, branch, finish, false)
        TS.each_named_child(node) do |child|
          case TS.python_node_type(child)
          when "elif_clause"
            unmatched, pending, ends = visit_arm(child, source, scope, parent, decorator, container, conditional, remaining, finish, pending)
            exited = ends unless remaining.inactive?
            remaining = unmatched
          when "else_clause"
            ends = visit(child, source, scope, parent, decorator, container, conditional, node, kind, remaining)
            exited = ends unless remaining.inactive?
          end
        end
        if pending
          @events << Event.new(exited ? EventKind::Revert : EventKind::Join, scope || MODULE_SCOPE)
        end
        if writes == binding_count
          discard_read_only_markers(first_event)
        elsif pending && !exited && binding_count - writes <= 16
          compact_writes(first_event, scope)
        end
        @guarded_scope = previous_guard
        return exited && !pending
      elsif kind == "boolean_operator"
        # The right operand can be skipped, including any := inside it.
        right_operand = TS.field(node, FIELD_RIGHT)
        test = TS.field(node, FIELD_LEFT).try { |left_operand| literal_condition(left_operand, source) }
        test = test.try { |condition_value| !condition_value } if AST.field_text(node, "operator", source) == "or"
        TS.each_named_child(node) do |child|
          on_right = child.id == right_operand.try(&.id)
          visit(child, source, scope, parent, decorator, container, conditional || (on_right && test.nil?), node, kind,
            on_right ? branch.under(test) : branch)
        end
      elsif kind == "conditional_expression"
        parts = [] of Node
        TS.each_named_arg(node) { |child| parts << child }
        if parts.size == 3
          test = literal_condition(parts[1], source)
          visit(parts[1], source, scope, parent, decorator, container, conditional, node, kind, branch)
          visit(parts[0], source, scope, parent, decorator, container, conditional || test.nil?, node, kind, branch.under(test))
          visit(parts[2], source, scope, parent, decorator, container, conditional || test.nil?, node, kind, branch.under(test.try { |v| !v }))
        end
      end
      # Argument reads happen before update or clear changes the mapping.
      if mutation
        changes = @mutations ||= [] of Mutation
        @events << Event.new(EventKind::Mutation, changes.size)
        changes << mutation
      end
      @events << Event.new(EventKind::Assignment, assignment_index) if assignment_index && !branch.inactive?
      if invalidated_names
        if kind == "with_item"
          invalidate(invalidated_names, scope, node, false, branch, temporary: conditional, context: context)
        else
          id = invalidate(invalidated_names, scope, node, conditional, branch)
          if id && kind == "augmented_assignment" && !conditional && branch.always? &&
             AST.field_text(node, "operator", source) == "+=" && (rhs = TS.field(node, FIELD_RIGHT)) &&
             (suffix = TreeSitterPythonRouteExtractor.string_literal(rhs, source))
            (@string_appends ||= {} of Int32 => String)[id] = suffix
          end
        end
      end
      kind.in?("return_statement", "raise_statement")
    end

    private def binding_count : Int32
      @assignments.size + @functions.size + @classes.size + (@invalidations.try(&.size) || 0) + (@mutations.try(&.size) || 0)
    end

    # An arm with an empty alternate needs only the original values of
    # the targets it writes. Keep the single-name path allocation-free.
    private def compact_writes(start : Int32, scope : Int32?) : Nil
      return unless @events[-2].kind.alternate?
      split = nil.as(Int32?)
      first = nil.as(Int32?)
      group = nil.as(Array(Int32)?)
      (start...(@events.size - 2)).each do |i|
        event = @events[i]
        case event.kind
        when .split?
          return if split
          split = i
        when .assignment?
          return unless split
          write = @assignments[event.index]
          return if write.scope != scope || !write.targets.empty? || write.name.includes?('[')
          if first
            (group ||= [first]) << event.index
          else
            first = event.index
          end
        when .read?, .key_read?, .attribute?, .call?
          next
        else
          return
        end
      end
      return unless split && first
      @events.pop
      if group
        groups = @write_groups ||= [] of Array(Int32)
        @events[split] = Event.new(EventKind::SaveGroup, groups.size)
        @events[-1] = Event.new(EventKind::JoinGroup, groups.size)
        groups << group
      else
        @events[split] = Event.new(EventKind::SaveBinding, first)
        @events[-1] = Event.new(EventKind::JoinBinding, first)
      end
    end

    # A guard without writes cannot change the bindings seen by a sibling
    # or a later statement. Compact its events in place to avoid copying a
    # whole scope during every extraction. Keep reads and calls in order.
    private def discard_read_only_markers(start : Int32) : Nil
      dest = start
      (start...@events.size).each do |i|
        event = @events[i]
        case event.kind
        when .split?, .alternate?, .accumulate?, .revert?, .join?
          next
        end
        @events[dest] = event unless i == dest
        dest += 1
      end
      @events.delete_at(dest, @events.size - dest) if dest < @events.size
    end

    # Evaluate a guard before saving its state. A returning arm contributes
    # its own reads but no bindings to the statements after the chain.
    private def visit_arm(node : Node, source : String, scope : Int32?, parent : Int32?, decorator : Bool,
                          container : String?, conditional : Bool, branch : Branch, finish : Int32, pending : Bool)
      kind = TS.python_node_type(node)
      condition = TS.field(node, "condition")
      body = TS.field(node, "consequence")
      test = condition.try { |expr| literal_condition(expr, source) }
      if test.nil? && body
        @decisions << Decision.new(TS.node_start_row(node) + 1, TS.node_start_row(body), TS.node_end_row(body), finish)
      end
      visit(condition, source, scope, parent, decorator, container, conditional, node, kind, branch) if condition
      split = test.nil? && !branch.inactive? && body
      if split
        @guarded_scope = scope
        @events << Event.new(EventKind::Split, scope || MODULE_SCOPE)
      end
      ends = body && visit(body, source, scope, parent, decorator, container, conditional, node, kind, branch.under(test))
      if split
        action = if ends && !conditional
                   EventKind::Revert
                 elsif pending
                   EventKind::Accumulate
                 else
                   EventKind::Alternate
                 end
        @events << Event.new(action, scope || MODULE_SCOPE)
        pending ||= !action.revert?
      end
      {branch.under(test.try { |value| !value }), pending, !!ends && test == true}
    end

    private def invalidate(names : Array(String), scope : Int32?, node : Node, conditional : Bool, branch : Branch, temporary : Bool = false, context : String? = nil) : Int32?
      return if names.empty?
      index = invalidations.size
      invalidations << Invalidation.new(names, scope, TS.node_start_row(node), conditional, temporary, context)
      @events << Event.new(EventKind::Invalidate, index) unless branch.inactive?
      index unless branch.inactive?
    end

    private def binding_names(node : Node, source : String, names = [] of String) : Array(String)
      case TS.python_node_type(node)
      when "identifier", "attribute"
        names << receiver_text(node, source)
      when "pattern_list", "tuple_pattern", "list_pattern", "list_splat_pattern", "dictionary_splat_pattern",
           "as_pattern_target", "delete_statement", "expression_list", "tuple", "list"
        TS.each_named_child(node) { |child| binding_names(child, source, names) }
      end
      names
    end

    # Avoid allocating generic node type names for ordinary Python leaves.
    private def unwrap(node : Node) : Node
      TS.python_node_type(node) == "parenthesized_expression" ? TS.unwrap_expression(node) : node
    end

    private def literal_condition(node : Node, source : String, depth : Int32 = 0) : Bool?
      return if depth >= 32
      node = unwrap(node)
      case TS.python_node_type(node)
      when "true"          then true
      when "false", "none" then false
      when "integer"
        TS.node_text(node, source).to_i64?.try { |number| !number.zero? }
      when "string", "concatenated_string"
        TreeSitterPythonRouteExtractor.string_literal(node, source).try { |text| !text.empty? }
      when "list", "tuple", "dictionary", "set"
        # A splat alone can expand to zero items. Any explicit item is
        # sufficient, even if its own value is false or unknown.
        unpack = false
        TS.each_named_arg(node) do |item|
          return true unless TS.python_node_type(item).in?("list_splat", "dictionary_splat")
          unpack = true
        end
        false unless unpack
      when "not_operator"
        TS.field(node, "argument").try { |arg| literal_condition(arg, source, depth + 1).try { |value| !value } }
      end
    end

    private def argument(arg : Node, source : String, kind : String) : Argument
      expr = arg
      expr_kind = kind
      if kind == "keyword_argument" || kind == "parenthesized_expression"
        if kind == "keyword_argument"
          key = AST.field_text(arg, "name", source)
          expr = TS.field(arg, FIELD_VALUE) || arg
        end
        expr = unwrap(expr)
        expr_kind = TS.python_node_type(expr)
      end
      elements = nil.as(Array(String)?)
      expr_text = TS.node_text(expr, source)
      strings = case expr_kind
                when "list", "tuple", "set"
                  items = [] of String
                  values = [] of String
                  TS.each_named_arg(expr) do |element|
                    items << TS.node_text(element, source)
                    TreeSitterPythonRouteExtractor.string_literal(element, source).try { |value| values << value }
                  end
                  elements = items
                  values
                end
      reference = case expr_kind
                  when "identifier", "attribute" then expr_text
                  when "call"                    then AST.field_text(expr, "function", source)
                  end
      literal = TreeSitterPythonRouteExtractor.string_literal(expr, source) if expr_kind.in?("string", "concatenated_string")
      Argument.new(arg.id == expr.id ? expr_text : TS.node_text(arg, source), key, expr_text, expr_kind,
        literal, strings, reference, elements, LibTreeSitter.ts_node_start_byte(expr).to_i)
    end

    # A trailing comma makes even a single index a tuple. Comments and
    # commas inside strings or nested expressions don't change the key.
    private def single_subscript?(node : Node) : Bool
      count = LibTreeSitter.ts_node_child_count(node)
      return true if count == 4
      count.times do |i|
        child = LibTreeSitter.ts_node_child(node, i)
        return false if !LibTreeSitter.ts_node_is_named(child) && TS.python_node_type(child) == ","
      end
      true
    end

    private def record_loop_keys(index : Int32, right : Node, source : String) : Nil
      return unless TS.python_node_type(right).in?("list", "tuple", "set")
      keys = [] of String
      TS.each_named_arg(right) do |item|
        return if keys.size >= 64
        keys << (TreeSitterPythonRouteExtractor.string_literal(item, source) || return)
      end
      (@loop_keys ||= {} of Int32 => Array(String))[index] = keys.uniq! unless keys.empty?
    end

    # Match only flat, fixed-length patterns. Flattening starred or nested
    # targets would shift subsequent elements to the wrong mappings.
    private def record_unpacking(left : Node, right : Node, kind : String, targets : Array(String), source : String) : Nil
      return unless kind.in?("expression_list", "list", "tuple")
      TS.each_named_arg(left) { |target| return unless TS.python_node_type(target) == "identifier" }
      elements = [] of Element
      TS.each_named_arg(right) do |item|
        expr = unwrap(item)
        return if TS.python_node_type(expr).in?("list_splat", "dictionary_splat", "named_expression")
        elements << Element.new(receiver_text(expr, source), TreeSitterPythonRouteExtractor.string_literal(expr, source))
      end
      (@unpackings ||= {} of Int32 => Array(Element))[@assignments.size] = elements if elements.size == targets.size
    end

    # A dict update can take one positional mapping and explicit keywords.
    # Unknown splats cannot establish a definite replacement.
    private def mapping_mutation(call : Call, arguments : Node?, source : String) : Mutation?
      keys = [] of String
      mapping = nil.as(String?)
      if call.name == "clear"
        return if !call.args.empty?
      else
        call.args.each_with_index do |arg, i|
          if keyword = arg.keyword
            keys << keyword
          elsif i == 0 && arg.kind == "dictionary" && arguments
            display = TS.first_named_arg(arguments) || return
            TS.each_named_arg(unwrap(display)) do |pair|
              return unless TS.python_node_type(pair) == "pair"
              key = TS.field(pair, "key") || return
              keys << (TreeSitterPythonRouteExtractor.string_literal(key, source) || return)
            end
          elsif i == 0 && arg.kind.in?("identifier", "attribute")
            mapping = arg.value
          else
            return
          end
        end
      end
      Mutation.new(call.receiver, call.scope, call.name, keys, mapping)
    end

    private def record_subscript_deletion(node, source, scope) : Nil
      case TS.python_node_type(node)
      when "expression_list", "tuple", "list"
        TS.each_named_arg(node) { |child| record_subscript_deletion(child, source, scope) }
      when "subscript"
        owner = TS.field(node, FIELD_VALUE) || return
        return unless TS.python_node_type(owner) == "identifier"
        deletions = @subscript_deletions ||= [] of Tuple(String, Int32?, Int32)
        deletions << {name_text(owner, source), scope, TS.node_start_row(node)}
      end
    end

    private def key_write(left : Node, source : String) : KeyWrite?
      owner = TS.field(left, FIELD_VALUE) || return
      return unless TS.python_node_type(owner) == "identifier" && single_subscript?(left)
      key = TS.field(left, FIELD_SUBSCRIPT) || return
      literal = TreeSitterPythonRouteExtractor.string_literal(key, source) || return
      KeyWrite.new(TS.node_text(owner, source), literal)
    end

    private record ReadKey, value : String, literal : Bool

    private def read_key(node : Node, source : String) : ReadKey?
      if key = TreeSitterPythonRouteExtractor.string_literal(node, source)
        ReadKey.new(key, true)
      else
        expr = unwrap(node)
        ReadKey.new(TS.node_text(expr, source), false) if PythonRequestKeys.expression?(TS.python_node_type(expr))
      end
    end

    # Mapping options for variable keys grow down from the positive limit.
    private def read_site(literal : Bool) : Int32
      literal ? @reads.size : PythonSourceIndex.key_site(@key_reads.try(&.size) || 0)
    end

    def self.key_site(index : Int32) : Int32
      Int32::MAX - index
    end

    private def membership_receiver(node : Node, source : String, site : Int32) : String
      expr = unwrap(node)
      if TS.python_node_type(expr) == "call" && (function = TS.field(expr, FIELD_FUNCTION)) &&
         AST.field_text(function, "attribute", source) == "keys" &&
         TS.field(expr, FIELD_ARGUMENTS).try { |args| TS.named_arg_count(args) == 0 } &&
         (owner = TS.field(function, FIELD_OBJECT))
        return mapping_receiver(owner, source, site)
      end
      mapping_receiver(expr, source, site)
    end

    private def mapping_receiver(node : Node, source : String, site : Int32, kind : String = TS.python_node_type(node), text : String? = nil) : String
      receiver = receiver_text(node, source, kind, text)
      if kind == "dictionary" || (kind == "call" && (receiver.starts_with?("dict") || receiver[0]?.try(&.uppercase?)))
        record_construction(node, source, site)
      elsif kind == "parenthesized_expression"
        record_construction(unwrap(node), source, site)
      end
      if kind.in?("conditional_expression", "boolean_operator", "parenthesized_expression", "named_expression", "await") ||
         (kind == "call" && (receiver.ends_with?(".copy()") || receiver.ends_with?(".to_dict()")))
        if options = mapping_alternatives(node, source, kind)
          (@mapping_options ||= {} of Int32 => Array(String))[site] = options
        end
      end
      receiver
    end

    # In a dict display, later splats can reintroduce an earlier key.
    # Keyword values are local overrides, never mapping sources.
    private def record_construction(node : Node, source : String, site : Int32) : Nil
      if TS.python_node_type(node) == "call"
        function = TS.field(node, FIELD_FUNCTION) || return
        return unless TS.python_node_type(function) == "identifier"
        constructor = TS.node_text(function, source)
        # A named class is only a candidate. The framework must confirm
        # that it inherits dict construction before any fields propagate.
        return unless constructor == "dict" || constructor[0]?.try(&.uppercase?)
        entries = TS.field(node, FIELD_ARGUMENTS) || return
      else
        return unless TS.python_node_type(node) == "dictionary"
        entries = node
      end
      positional = false
      sources = [] of String
      overrides = [] of String
      TS.each_named_arg(entries) do |entry|
        case TS.python_node_type(entry)
        when "dictionary_splat"
          operand = TS.first_named_arg(entry) || return
        when "keyword_argument"
          overrides << AST.field_text(entry, "name", source)
          next
        when "pair"
          if !sources.empty? && (key = TS.field(entry, "key")) && (literal = TreeSitterPythonRouteExtractor.string_literal(key, source))
            overrides << literal
          end
          next
        when "list_splat", "generator_expression"
          return
        else
          return unless constructor && sources.empty? && overrides.empty?
          positional = true
          operand = entry
        end
        overrides.clear unless constructor
        sources << receiver_text(operand, source)
      end
      return if sources.empty?
      (@constructions ||= {} of Int32 => Construction)[site] = Construction.new(constructor, positional, overrides)
      (@mapping_options ||= {} of Int32 => Array(String))[site] = sources
    end

    # Descend only through expressions that can preserve the mapping itself.
    # The result of get("outer"), for example, is a child value.
    private def mapping_alternatives(node : Node, source : String, kind : String, depth : Int32 = 0) : Array(String)?
      return if depth >= 32
      case kind
      when "parenthesized_expression", "await", "named_expression"
        inner = (kind == "named_expression" ? TS.field(node, FIELD_VALUE) : TS.first_named_arg(node)) || return
        return mapping_alternatives(inner, source, TS.python_node_type(inner), depth + 1)
      when "call"
        function = TS.field(node, FIELD_FUNCTION) || return
        method = AST.field_text(function, "attribute", source)
        return unless method == "to_dict" || (method == "copy" && TS.field(node, FIELD_ARGUMENTS).try { |args| TS.named_arg_count(args) == 0 })
        owner = TS.field(function, FIELD_OBJECT) || return
        options = mapping_alternatives(owner, source, TS.python_node_type(owner), depth + 1) || return
        return options.map! { |value| "#{value}.#{method}()" }
      when "conditional_expression"
        parts = [] of Node
        TS.each_named_arg(node) { |part| parts << part }
        return unless parts.size == 3
        left, guard, right = parts
        take_left = literal_condition(guard, source)
      when "boolean_operator"
        left = TS.field(node, FIELD_LEFT) || return
        right = TS.field(node, FIELD_RIGHT) || return
        take_left = literal_condition(left, source)
        take_left = take_left.try { |truth| !truth } if AST.field_text(node, "operator", source) == "and"
      else
        return
      end

      values = [] of String
      {left, right}.each_with_index do |operand, i|
        next if !take_left.nil? && take_left != (i == 0)
        operand_kind = TS.python_node_type(operand)
        if nested = mapping_alternatives(operand, source, operand_kind, depth + 1)
          values.concat(nested)
        else
          values << receiver_text(operand, source, operand_kind)
        end
      end
      values
    end

    private def add_read(receiver : String, key : String, scope : Int32?, node : Node, branch : Branch, literal : Bool) : Nil
      reads = literal ? @reads : (@key_reads ||= [] of Read)
      @events << Event.new(literal ? EventKind::Read : EventKind::KeyRead, reads.size) unless branch.inactive?
      reads << Read.new(receiver, key, scope, TS.node_start_row(node))
    end

    # A write/delete target is not an input. Expressions used to compute
    # its object, key or RHS still contain ordinary reads of their own.
    private def read_context?(node : Node, outer : Node?, outer_kind : String?) : Bool
      32.times do
        ancestor = outer || return true
        case outer_kind || TS.python_node_type(ancestor)
        when "assignment"
          return TS.field(ancestor, FIELD_LEFT).try(&.id) != node.id
        when "for_statement", "for_in_clause"
          return TS.field(ancestor, FIELD_LEFT).try(&.id) != node.id
        when "as_pattern"
          return TS.field(ancestor, "alias").try(&.id) != node.id
        when "delete_statement"
          return false
        when "pattern_list", "tuple_pattern", "list_pattern", "parenthesized_expression", "expression_list", "as_pattern_target"
          node = ancestor
          outer = TS.parent(node)
          outer_kind = nil
        else
          return true
        end
      end
      true
    end

    # Optional request maps often have a fallback, e.g. (request.params or {}).
    private def receiver_text(node : Node, source : String, kind : String = TS.python_node_type(node), text : String? = nil, depth : Int32 = 0) : String
      expr = node
      32.times do
        case kind
        when "parenthesized_expression", "await"
          expr = TS.first_named_arg(expr) || break
        when "named_expression"
          expr = TS.field(expr, FIELD_VALUE) || break
        when "conditional_expression"
          parts = [] of Node
          TS.each_named_arg(expr) { |part| parts << part }
          break unless parts.size == 3
          test = literal_condition(parts[1], source)
          break if test.nil?
          expr = test ? parts[0] : parts[2]
        when "boolean_operator"
          break unless AST.field_text(expr, "operator", source) == "or" &&
                       (right = TS.field(expr, FIELD_RIGHT)) && TS.node_text(unwrap(right), source) == "{}"
          expr = TS.field(expr, FIELD_LEFT) || break
        else
          break
        end
        kind = TS.python_node_type(expr)
        text = nil
      end
      # Only the outer call can produce the mapping. Splitting at the
      # first '(' would promote request.json().get("nested") to the body.
      if depth < 32 && kind == "call"
        if function = TS.field(expr, FIELD_FUNCTION)
          method = AST.field_text(function, "attribute", source)
          if method.in?("json", "get_json", "post", "form", "to_dict") ||
             (method.in?("copy", "items") && TS.field(expr, FIELD_ARGUMENTS).try { |args| TS.named_arg_count(args) == 0 })
            return "#{receiver_text(function, source, depth: depth + 1)}()"
          elsif method == "loads" && AST.field_text(function, "object", source) == "json"
            return json_receiver(expr, source, depth + 1) || text || TS.node_text(expr, source)
          end
        end
      end
      value = text || name_text(expr, source)
      if depth < 32 && kind == "attribute" && (value.includes?('(') || value.includes?(' ') || value.includes?('\n') || value.includes?('\t'))
        if (owner = TS.field(expr, FIELD_OBJECT)) && (member = TS.field(expr, FIELD_ATTRIBUTE))
          # Canonicalize one link at a time, including calls in a chain
          # such as (request).args.copy( ).to_dict(flat=False).
          normalized = receiver_text(owner, source, depth: depth + 1)
          return "#{normalized}.#{TS.node_text(member, source)}"
        end
      end
      value
    end

    # Canonicalize the input to json.loads, including s=, await and
    # get_data options. A literal mentioning request.data is not an input.
    private def json_receiver(node : Node, source : String, depth : Int32) : String?
      arguments = TS.field(node, FIELD_ARGUMENTS) || return
      TS.each_named_arg(arguments) do |arg|
        if TS.python_node_type(arg) == "keyword_argument"
          next unless AST.field_text(arg, "name", source) == "s"
          arg = TS.field(arg, FIELD_VALUE) || return
        end
        expr = unwrap(arg)
        if TS.python_node_type(expr) == "await"
          expr = unwrap(TS.first_named_arg(expr) || return)
        end
        if TS.python_node_type(expr) == "call"
          function = TS.field(expr, FIELD_FUNCTION) || return
          return unless AST.field_text(function, "attribute", source) == "get_data"
          return "json.loads(#{receiver_text(function, source, depth: depth)}())"
        end
        return unless TS.python_node_type(expr) == "attribute" && AST.field_text(expr, "attribute", source) == "data"
        return "json.loads(#{receiver_text(expr, source, depth: depth)})"
      end
      nil
    end

    private def definition_row(node : Node, decorator : Bool) : Int32?
      return unless decorator
      parent = TS.parent(node) || return
      return unless TS.python_node_type(parent) == "decorator"
      decorated = TS.parent(parent) || return
      TS.field(decorated, "definition").try { |definition| TS.node_start_row(definition) }
    end

    private def binding(node : Node, source : String, parent : Node?, kind : String?) : String?
      while parent && kind == "parenthesized_expression"
        node = parent
        parent = TS.parent(node)
        kind = parent.try { |ancestor| TS.python_node_type(ancestor) }
      end
      return unless parent && kind == "assignment" && TS.field(parent, FIELD_RIGHT).try(&.id) == node.id
      AST.field_text(parent, "left", source)
    end

    private def declaration(node : Node, source : String, scope : Int32?, lambda_id : Int32? = nil) : Declaration
      bases = [] of String
      params = TS.field(node, FIELD_PARAMETERS)
      parameters = Array(Parameter).new(params ? LibTreeSitter.ts_node_named_child_count(params).to_i : 0)
      if supers = TS.field(node, "superclasses")
        TS.each_named_arg(supers) { |base| bases << TS.node_text(base, source) }
      end
      positional_only = false
      if params
        TS.each_named_arg(params) do |param|
          name = case TS.python_node_type(param)
                 when "positional_separator"
                   positional_only = true
                   next
                 when "identifier", "list_splat_pattern", "dictionary_splat_pattern" then param
                 when "typed_parameter"                                              then TS.first_named_arg(param)
                 else                                                                     TS.field(param, "name")
                 end
          next unless name
          param_type = TS.field(param, "type").try { |part| name_text(part, source) }.to_s
          parameters << Parameter.new(name_text(name, source), param_type, AST.field_text(param, "value", source))
        end
      end
      body = TS.field(node, FIELD_BODY) || node
      name = lambda_id ? "<lambda>" : AST.field_text(node, "name", source)
      Declaration.new(name, lambda_id || TS.node_start_row(node), TS.node_end_row(node),
        scope, bases, parameters, TS.node_text(body, source), TS.node_start_row(body), AST.field_text(node, "return_type", source), positional_only)
    end

    private def collect_imports(node : Node, source : String, scope : Int32?, branch : Branch)
      mod = TS.field(node, "module_name")
      prefix = mod.try { |part| TS.node_text(part, source) }
      TS.each_named_arg(node) do |item|
        next if mod.try(&.id) == item.id
        next unless TS.python_node_type(item).in?("aliased_import", "dotted_name")
        target = TS.node_text(TS.field(item, "name") || item, source)
        renamed = TS.field(item, "alias")
        name = renamed.try { |part| TS.node_text(part, source) } || target
        # `import package.module` binds package, while `as alias` binds
        # the whole imported module. Resolve qualified uses from that root.
        if prefix.nil? && renamed.nil?
          name = target.partition('.').first
          target = name
        end
        @imports << Import.new(name, prefix ? "#{prefix}.#{target}" : target, TS.node_start_row(item), scope, branch)
      end
    end
  end
end
