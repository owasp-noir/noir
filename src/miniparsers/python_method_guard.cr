require "../ext/tree_sitter/tree_sitter"

module Noir::PythonMethodGuard
  extend self
  alias TS = TreeSitter
  alias Node = LibTreeSitter::TSNode

  # Only specialize the entry path while the framework request is known.
  # An unsupported condition or potential mutation resumes the ordinary scan.
  def lines_for(lines : Array(String), method : String, *, request_argument : Bool = false) : Array(String)
    return lines unless lines.any?(&.includes?("request.method"))
    source = lines.join('\n')
    TS.parse_python(source) do |root|
      return lines if TS.node_has_error?(root)
      handler = TS.first_named_child(root)
      return lines unless handler && TS.node_type(handler) == "function_definition"
      parameters = TS.field(handler, "parameters") || return lines
      signature = TS.node_text(parameters, source)
      if request_argument
        # DRF passes the request immediately after the action's receiver.
        return lines unless signature.matches?(/\A\(\s*\w+\s*,\s*request\s*[:,)]/)
      else
        # Flask and Quart expose a proxy. A handler argument can shadow it.
        return lines if signature.matches?(/\brequest\b/)
      end
      body = TS.field(handler, "body") || return lines
      scoped = lines.dup
      Specializer.new(source, method, scoped).scope(body)
      return scoped
    end
    lines
  rescue
    lines
  end

  private class Specializer
    # Only local names assigned on the selected path enter this table.
    # Collections are safe until a potential mutation stops specialization.
    private alias Binding = String | Bool | Array(String)
    @bindings : Hash(String, Binding)?

    def initialize(@source : String, @method : String, @lines : Array(String))
    end

    private enum Flow
      Continue
      Exit
      Unknown
    end

    def scope(body : Node, depth = 0) : Flow
      return Flow::Unknown if depth > 24
      TS.each_named_arg(body) do |statement|
        case TS.node_type(statement)
        when "expression_statement"
          return Flow::Unknown unless safe_expression?(statement)
        when "return_statement", "raise_statement"
          specialize_value(statement)
          return Flow::Exit
        when "if_statement", "match_statement"
          selection = TS.node_type(statement) == "if_statement" ? select_if(statement) : select_case(statement)
          return Flow::Unknown if selection.nil?
          selected = selection.as?(Node)
          flow = selected ? scope(selected, depth + 1) : Flow::Continue
          # Unknown statements can invalidate the request binding, but a
          # direct return still prevents fallthrough out of this suite.
          if selected && flow.unknown?
            TS.each_named_arg(selected) do |child|
              flow = Flow::Exit if TS.node_type(child).in?("return_statement", "raise_statement")
            end
          end
          retain_suite(statement, selected)
          if flow.exit?
            tail = TS.node_end_row(statement) + 1
            @lines.fill("", tail, TS.node_end_row(body) - tail + 1)
          end
          return flow unless flow.continue?
        else
          return Flow::Unknown
        end
      end
      Flow::Continue
    end

    private def safe_expression?(statement) : Bool
      expr = TS.first_named_arg(statement) || return false
      case TS.node_type(expr)
      when "string"
        TS.node_text(expr, @source).matches?(/\A[ru]?['"]/i)
      when "assignment"
        target = TS.field(expr, "left") || return false
        return false unless TS.node_type(target) == "identifier" && TS.node_text(target, @source) != "request"
        return false if TS.field(expr, "type")
        value = TS.field(expr, "right") || return false
        name = TS.node_text(target, @source)
        known = binding(TS.unwrap_expression(value))
        unless known.nil?
          # A resolved Boolean can contain an unevaluated request read.
          row = TS.node_start_row(value)
          if known.is_a?(Bool) && row == TS.node_end_row(value) && !@lines[row].includes?(';')
            replace_inline(value, known ? "True" : "False")
          end
          (@bindings ||= {} of String => Binding)[name] = known
          return true
        end
        # Evaluate the right side before replacing an existing local.
        specialize_value(value)
        @bindings.try &.delete(name)
        # Continue through plain mapping aliases and literal assignments only.
        TS.node_text(value, @source).matches?(/\A(?:request\.(?:args|form|headers|cookies|GET|POST|query_params)|["']\w+["'])\z/)
      else
        false
      end
    end

    # nil means unknown, :skip means no suite can run for this method.
    private def select_if(statement) : (Node | Symbol)?
      clauses = [statement]
      TS.each_named_arg(statement) do |child|
        clauses << child if TS.node_type(child).in?("elif_clause", "else_clause")
      end
      clauses.each do |clause|
        if condition = TS.field(clause, "condition")
          matches = test(condition)
          return if matches.nil?
          next unless matches
        end
        return TS.field(clause, "consequence") || TS.field(clause, "body")
      end
      :skip
    end

    # A trailing comma alone turns a match subject or case into a sequence.
    private def sequence?(node) : Bool
      LibTreeSitter.ts_node_child_count(node).times do |index|
        return true if TS.node_type(LibTreeSitter.ts_node_child(node, index)) == ","
      end
      false
    end

    private def select_case(statement) : (Node | Symbol)?
      return if sequence?(statement)
      subject = TS.field(statement, "subject") || return
      method = receiver(subject) || return
      cases = TS.field(statement, "body") || return
      TS.each_named_arg(cases) do |clause|
        return if sequence?(clause) || TS.field(clause, "guard")
        pattern = TS.first_named_arg(clause) || return
        raw = TS.node_text(pattern, @source)
        unless raw == "_"
          verbs = raw.split('|').map { |part| literal(part.strip) || return }
          next unless verbs.includes?(method)
        end
        return TS.field(clause, "consequence")
      end
      :skip
    end

    # Preserve rows and the suite's original indentation for downstream parsers.
    private def retain_suite(statement, selected)
      first = TS.node_start_row(statement)
      last = TS.node_end_row(statement)
      indent = @lines[first][/^\s*/]
      unless selected
        @lines.fill("", first, last - first + 1)
        @lines[first] = "#{indent}pass"
        return
      end
      start = LibTreeSitter.ts_node_start_point(selected)
      row = start.row.to_i
      @lines.fill("", first, row - first)
      if @lines[row].byte_slice(0, start.column).blank?
        @lines[first] = "#{indent}if True:"
      else
        @lines[row] = "#{indent}if True: " + @lines[row].byte_slice(start.column..)
      end
      tail = TS.node_end_row(selected) + 1
      @lines.fill("", tail, last - tail + 1)
    end

    private def parts(node)
      result = [] of Node
      TS.each_named_arg(node) { |part| result << part }
      result
    end

    private def binding(node) : Binding?
      case TS.node_type(node)
      when "identifier"
        lookup(node)
      when "string"
        literal(TS.node_text(node, @source))
      when "list", "tuple", "set"
        verbs(node)
      when "comparison_operator", "not_operator", "boolean_operator"
        test(node)
      when "attribute", "call"
        receiver(node)
      end
    end

    private def lookup(node) : Binding?
      @bindings.try &.[TS.node_text(node, @source)]?
    end

    private def receiver(node) : String?
      node = TS.unwrap_expression(node)
      text = TS.node_text(node, @source)
      case text
      when "request.method", "request.method.upper()" then @method
      when "request.method.lower()"                   then @method.downcase
      else
        case TS.node_type(node)
        when "identifier"
          lookup(node).as?(String)
        when "call"
          match = text.match(/\A(\w+)\.(upper|lower)\(\)\z/) || return
          value = @bindings.try(&.[match[1]]?).as?(String) || return
          match[2] == "lower" ? value.downcase : value.upcase
        end
      end
    end

    private def verbs(node) : Array(String)?
      case TS.node_type(node)
      when "identifier"
        lookup(node).as?(Array(String))
      when "list", "tuple", "set"
        parts(node).map do |arg|
          literal(TS.node_text(arg, @source)) || receiver(arg) || return
        end
      end
    end

    private def literal(text) : String?
      text.match(/\A(["'])([a-zA-Z]+)\1\z/).try &.[2]
    end

    private def test(expr, depth = 0) : Bool?
      return if depth > 24
      node = TS.unwrap_expression(expr)
      case TS.node_type(node)
      when "identifier"
        lookup(node).as?(Bool)
      when "comparison_operator"
        compare(node)
      when "not_operator"
        value = test(TS.field(node, "argument") || return, depth + 1)
        !value unless value.nil?
      when "boolean_operator"
        left = test(TS.field(node, "left") || return, depth + 1)
        return if left.nil?
        # Python does not evaluate the right operand on a short circuit.
        case TS.node_text(TS.field(node, "operator") || return, @source)
        when "and" then return false unless left
        when "or"  then return true if left
        else            return
        end
        test(TS.field(node, "right") || return, depth + 1)
      end
    end

    private def compare(node) : Bool?
      args = parts(node).map { |part| TS.unwrap_expression(part) }
      return unless args.size == 2
      op = TS.node_text(TS.field(node, "operators") || return, @source)
      case op
      when "==", "!="
        args.reverse! unless receiver(args.first)
        method = receiver(args.first) || return
        verb = literal(TS.node_text(args.last, @source)) || receiver(args.last) || return
        (method == verb) == (op == "==")
      when "in", "not in"
        method = receiver(args.first) || return
        group = verbs(args.last) || return
        group.includes?(method) == (op == "in")
      end
    end

    private def select_value(node, depth) : Node?
      return if depth > 24
      arms = parts(node)
      return unless arms.size == 3
      choice = test(arms[1])
      return if choice.nil?
      selected = choice ? arms.first : arms.last
      inner = TS.unwrap_expression(selected)
      return selected unless TS.node_type(inner) == "conditional_expression"
      select_value(inner, depth + 1) || selected
    end

    private def replace_inline(node, text)
      start = LibTreeSitter.ts_node_start_point(node)
      finish = LibTreeSitter.ts_node_end_point(node)
      line = @lines[start.row]
      @lines[start.row] = line.byte_slice(0, start.column) + text + line.byte_slice(finish.column..)
    end

    private def retain_value(node, selected)
      start = LibTreeSitter.ts_node_start_point(node)
      finish = LibTreeSitter.ts_node_end_point(node)
      if start.row == finish.row
        replace_inline(node, TS.node_text(selected, @source))
        return
      end
      prefix = @lines[start.row].byte_slice(0, start.column)
      suffix = @lines[finish.row].byte_slice(finish.column..)

      # Surrounding parentheses keep the continuation valid across blank
      # rows. Leave the selected expression and closing delimiter in place.
      parent = TS.parent(node) || return
      return unless TS.node_type(parent).in?("parenthesized_expression", "argument_list", "subscript", "tuple", "list")
      first = LibTreeSitter.ts_node_start_point(selected)
      last = LibTreeSitter.ts_node_end_point(selected)
      @lines.fill("", start.row.to_i, first.row.to_i - start.row.to_i)
      @lines.fill("", last.row.to_i + 1, finish.row.to_i - last.row.to_i)
      @lines[last.row] = @lines[last.row].byte_slice(0, last.column)
      indent = first.row == start.row ? "" : @lines[first.row][/^\s*/]
      @lines[first.row] = indent + @lines[first.row].byte_slice(first.column..)
      @lines[start.row] = prefix + @lines[start.row]
      @lines[finish.row] += suffix
    end

    # A ternary may select a key, a whole mapping or the read itself.
    private def specialize_value(node, depth = 0) : Nil
      return if depth > 24
      case TS.node_type(node)
      when "conditional_expression"
        selected = select_value(node, depth) || return
        retain_value(node, selected)
      when "return_statement", "raise_statement", "parenthesized_expression", "call", "argument_list", "keyword_argument", "subscript", "tuple"
        # Only walk past inert operands. An earlier call or assignment can
        # change the method before Python evaluates a later argument.
        TS.each_named_arg(node) do |child|
          case TS.node_type(child)
          when "identifier", "integer"
            next
          when "attribute"
            break unless TS.node_text(child, @source).matches?(/\A\w+(?:\.\w+)+\z/)
          when "string"
            break unless TS.node_text(child, @source).matches?(/\A[ru]?['"]/i)
          else
            specialize_value(child, depth + 1)
            break
          end
        end
      end
    end
  end
end
