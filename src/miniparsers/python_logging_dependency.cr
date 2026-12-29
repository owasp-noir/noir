require "./python_source_index"

module Noir
  # Recognize side-effect-only FastAPI dependencies. A log call somewhere
  # in a guard is insufficient. Unknown effects keep the inputs public.
  class PythonLoggingDependency
    private alias TS = TreeSitter
    private alias AST = EntryPointSyntax
    private alias Node = LibTreeSitter::TSNode
    private alias Index = PythonSourceIndex

    private LEVELS  = %w[debug info warning error exception critical log]
    private RECORDS = %w[Log AuditLog AccessLog LogEntry AuditLogEntry]

    @record : String?
    @persisted = false
    @logged = false
    @audit_processing = false
    @locals = Set(String).new

    def initialize(@index : Index, @function : Index::Declaration, @request : String)
    end

    def logging_only?(lines : Array(String)) : Bool
      return false if @index.decorators.has_key?(@function.row)
      # Restore the first statement's indentation for multi-line suites.
      body = if @function.body_row == @function.row
               @function.body
             else
               lines[@function.body_row..@function.end_row].join('\n')
             end
      valid = true
      TS.parse_python(body) do |root|
        valid = !TS.node_has_error?(root)
        TS.walk(root) do |node|
          next unless valid
          case TS.node_type(node)
          when "return_statement", "raise_statement", "assert_statement", "yield", "delete_statement",
               "global_statement", "nonlocal_statement", "with_statement", "function_definition", "class_definition",
               "lambda", "augmented_assignment", "named_expression", "import_statement", "import_from_statement"
            valid = false
          when "subscript"
            # A missing key can reject a request even without an
            # explicit raise. Do not hide such an implicit guard.
            owner = AST.field_text(node, "value", body)
            valid = owner == "#{@request}.scope" || (@locals.includes?(owner) && local_subscript?(node, body, owner))
          when "assignment"
            valid = local_write?(node, body)
          when "call"
            valid = known_call?(node, body)
          end
        end
      end
      valid && (@record ? @persisted : @logged && !@audit_processing)
    end

    private def local_subscript?(node, body, owner) : Bool
      parent = TS.parent(node) || return false
      return true if TS.node_type(parent) == "assignment" && TS.field(parent, "left").try(&.id) == node.id
      # A literal lookup inside a matching membership guard is safe.
      key = TS.field(node, "subscript") || return false
      return false unless TS.node_type(key) == "string"
      while ancestor = TS.parent(parent)
        if TS.node_type(ancestor) == "if_statement"
          return false unless TS.field(ancestor, "consequence").try(&.id) == parent.id
          condition = AST.field_text(ancestor, "condition", body)
          test = "#{TS.node_text(key, body)} in #{owner}"
          return condition == test || condition == "#{owner} and #{test}"
        end
        parent = ancestor
      end
      false
    end

    private def local_write?(node, body) : Bool
      target = TS.field(node, "left") || return false
      case TS.node_type(target)
      when "identifier"
        name = TS.node_text(target, body)
        return false if name == @record || @function.params.any?(&.name.==(name))
        value = TS.field(node, "right") || return false
        @locals.delete(name)
        case TS.node_type(value)
        when "await"
          @locals << name if TS.node_text(value, body) == "await #{@request}.json()"
        when "dictionary", "dictionary_comprehension"
          @locals << name
        when "call"
          callee = AST.field_text(value, "function", body)
          if RECORDS.includes?(imported(callee).to_s.rpartition('.').last)
            return false if @record || !AST.arguments(value).any? { |arg| AST.field_text(arg, "name", body) == "event" }
            @record = name
          end
        end
        true
      when "subscript"
        @locals.includes?(AST.field_text(target, "value", body))
      when "attribute"
        AST.field_text(target, "object", body) == @record
      else
        false
      end
    end

    private def imported(name)
      @index.import_target(name, @function.row, @function.end_row + 1)
    end

    private def logger?(receiver) : Bool
      binding = @index.visible_binding(receiver, @function.row, @function.end_row + 1)
      return false unless binding.is_a?(Index::Assignment) && binding.kind == "call"
      return false if binding.conditional
      return false if binding.scope.nil? && !@index.unique_module_binding(receiver)
      @index.calls.any? do |call|
        call.binding == receiver && call.row == binding.row && call.scope == binding.scope &&
          @index.import_target(call.callee, call.scope, call.row) == "logging.getLogger"
      end
    end

    private def known_call?(node, body) : Bool
      callee = AST.field_text(node, "function", body)
      receiver, _, method = callee.rpartition('.')
      target = imported(callee)
      if (target && target.starts_with?("logging.") && LEVELS.includes?(target.lchop("logging."))) ||
         (LEVELS.includes?(method) && logger?(receiver))
        @logged = true
        return true
      end

      if record = @record
        if method == "add" && @function.params.any?(&.name.==(receiver))
          args = AST.arguments(node)
          return false unless args.size == 1 && TS.node_text(args.first, body) == record
          @persisted = true
          return true
        end
        if target && RECORDS.includes?(target.rpartition('.').last)
          parent = TS.parent(node) || return false
          return TS.node_type(parent) == "assignment" && AST.field_text(parent, "left", body) == record
        end
      end

      # Local mapping reads and redaction/serialization for audit records.
      if method.in?("get", "getlist", "items")
        return true if @locals.includes?(receiver)
        return receiver.starts_with?("#{@request}.") && receiver.partition('.').last.in?("query_params", "headers", "cookies", "path_params")
      end
      return true if method == "update" && @locals.includes?(receiver)
      return true if receiver == @request && method.in?("body", "json")
      return true if target.in?("itertools.chain", "json.dumps")
      # Allow record formatting only when we also see a persisted event.
      @audit_processing = true
      return false if TS.parent(node).try { |parent| TS.node_type(parent) == "expression_statement" }
      target == "pendulum.parse" || (method == "get_name" && AST.arguments(node).empty? && @function.params.any?(&.name.==(receiver))) ||
        (method == "redact" && !target.nil?) || (method.starts_with?("_mask_") && @index.unique_module_binding(callee).is_a?(Index::Declaration))
    end
  end
end
