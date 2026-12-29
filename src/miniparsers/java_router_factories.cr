# A factory may be declared after its caller, including in another file.
# Capture only its expression and resolved names, never the file's TSNodes.
class Noir::JavaRouterComposition
  private class Factories
    private record Term, kind : Symbol, name : String = "", args : Array(Term)? = nil,
      key : Key? = nil, branches : Tuple(Array(Branch), Array(Branch))? = nil
    private record Rule, parameters : Hash(String, String), body : Term
    private record Verb, name : String
    private alias Value = String | Verb | Array(Branch)

    EMPTY_PARAMETERS = {} of String => String
    @rules = {} of Key => Rule?
    @names = Set(String).new

    def empty? : Bool
      @rules.empty?
    end

    def add_method(owner : String, name : String, params : Node, method : Node, scope : Scope, parser : Predicates)
      count = TS.named_arg_count(params)
      key = {owner, name + (count.zero? ? "()" : "(#{count})")}
      @names << name
      # Reserve the signature even for unsupported bodies. A second
      # overload of the same arity makes the choice ambiguous.
      duplicate = @rules.has_key?(key)
      @rules[key] = nil
      return if duplicate || count > Predicates::MAX_DEPTH
      parameters = count.zero? ? EMPTY_PARAMETERS : {} of String => String
      TS.each_named_arg(params) do |param|
        return unless TS.node_type?(param, "formal_parameter")
        id = TS.field(param, "name") || return
        type = TS.field(param, "type") || return
        typename = TS.node_text(type, scope.source).rpartition('.')[2]
        return unless typename.in?("String", "HttpMethod", "RequestPredicate")
        parameters[TS.node_text(id, scope.source)] = typename
      end
      body = TS.field(method, "body") || return
      return unless TS.named_arg_count(body) == 1
      statement = TS.first_named_arg(body) || return
      return unless TS.node_type?(statement, "return_statement")
      expr = TS.first_named_arg(statement) || return
      @rules[key] = Rule.new(parameters, Compiler.new(scope, parser, parameters).compile(expr))
    end

    def add_field(key : Key, expr : Node, scope : Scope, parser : Predicates)
      parameters = EMPTY_PARAMETERS
      @rules[key] = @rules.has_key?(key) ? nil : Rule.new(parameters, Compiler.new(scope, parser, parameters).compile(expr))
    end

    def lookup(node : Node, nested : Bool, scope : Scope, parser : Predicates) : Array(Branch)?
      if TS.node_type?(node, "method_invocation")
        id = TS.field(node, "name") || return
        return unless @names.includes?(TS.node_text(id, scope.source))
      end
      key = scope.reference(node, allow_arguments: true) || return
      rule = @rules[key]? || return
      if rule.parameters.empty?
        return Evaluation.new(@rules, parser).evaluate(rule.body, nested).as?(Array(Branch)) || [] of Branch
      end
      args = TS.field(node, "arguments")
      compiler = Compiler.new(scope, parser, EMPTY_PARAMETERS)
      call = Term.new(:call, key: key, args: args.try { |list| compiler.arguments(list, 0) })
      Evaluation.new(@rules, parser).evaluate(call, nested).as?(Array(Branch)) || [] of Branch
    end

    private class Compiler
      def initialize(@scope : Scope, @parser : Predicates, @parameters : Hash(String, String))
      end

      def arguments(list : Node, depth : Int32) : Array(Term)
        args = [] of Term
        TS.each_named_arg(list) do |arg|
          return [] of Term if args.size >= Predicates::MAX_BRANCHES
          args << compile(arg, depth + 1)
        end
        args
      end

      def compile(node : Node, depth = 0) : Term
        return Term.new(:unknown) if depth > Predicates::MAX_DEPTH
        source = @scope.source
        case TS.node_type(node)
        when "parenthesized_expression"
          inner = TS.first_named_arg(node) || return Term.new(:unknown)
          return compile(inner, depth + 1)
        when "binary_expression"
          if (op = TS.field(node, "operator")) && TS.node_text(op, source) == "+" &&
             (left = TS.field(node, "left")) && (right = TS.field(node, "right"))
            return Term.new(:concat, args: [compile(left, depth + 1), compile(right, depth + 1)])
          end
        when "identifier", "field_access", "string_literal"
          text = TS.node_text(node, source)
          return Term.new(:parameter, text) if @parameters.has_key?(text)
          # A parameter of the enclosing router can shadow a class constant.
          if @scope.formal_parameter?(node, text)
            if value = @parser.router_arguments.try(&.[text]?)
              return Term.new(:string, value)
            end
            return Term.new(:unknown)
          end
          qualifier, _, name = text.rpartition('.')
          if Predicates::VERBS.includes?(name) && (qualifier.empty? || qualifier.rpartition('.')[2] == "HttpMethod")
            return Term.new(:verb, name)
          end
          if path = @parser.resolve_path(text)
            return Term.new(:string, path)
          end
          return Term.new(:call, key: @scope.reference(node))
        when "method_invocation"
          id = TS.field(node, "name") || return Term.new(:unknown)
          name = TS.node_text(id, source)
          list = TS.field(node, "arguments") || return Term.new(:unknown)
          receiver = TS.field(node, "object")
          if receiver && name.in?("and", "or", "negate")
            args = arguments(list, depth)
            return Term.new(:unknown) unless args.size == (name == "negate" ? 0 : 1)
            return Term.new(:combine, name, args.unshift(compile(receiver, depth + 1)))
          end
          if !receiver || TS.node_text(receiver, source).rpartition('.')[2] == "RequestPredicates"
            if name.in?("method", "methods", "path") || Predicates::VERBS.includes?(name)
              return Term.new(:native, name, arguments(list, depth))
            end
            if name.in?("accept", "contentType", "headers", "queryParam", "param", "pathExtension", "all")
              return summary(node)
            end
          end
          return Term.new(:call, args: arguments(list, depth), key: @scope.reference(node, allow_arguments: true))
        when "lambda_expression"
          return summary(node) if @parameters.empty?
        end
        Term.new(:unknown)
      end

      private def summary(node : Node) : Term
        Term.new(:branches, branches: {@parser.summary(node, false), @parser.summary(node, true)})
      end
    end

    # Bind expressions in the caller's scope. A predicate inside negate()
    # tests a complete path even if its surrounding factory is nested.
    private record Binding, type : String, term : Term, caller : Hash(String, Binding)

    private class Evaluation
      @remaining = 256

      def initialize(@rules : Hash(Key, Rule?), @parser : Predicates)
      end

      def evaluate(term : Term, nested : Bool, env = {} of String => Binding, depth = 0) : Value?
        # Bound both cyclic calls and repeated expansion of the same argument.
        @remaining -= 1
        return if @remaining < 0 || depth > Predicates::MAX_DEPTH
        case term.kind
        when :string
          term.name
        when :verb
          Verb.new(term.name)
        when :branches
          term.branches.try(&.[nested ? 1 : 0])
        when :parameter
          input = env[term.name]? || return
          value = evaluate(input.term, nested, input.caller, depth + 1)
          case input.type
          when "String"           then value.as?(String)
          when "HttpMethod"       then value.as?(Verb)
          when "RequestPredicate" then value.as?(Array(Branch))
          end
        when :call
          key = term.key || return
          rule = @rules[key]? || return
          bindings = {} of String => Binding
          rule.parameters.each_with_index do |(name, type), i|
            actual = term.args.try(&.[i]?) || return
            bindings[name] = Binding.new(type, actual, env)
          end
          evaluate(rule.body, nested, bindings, depth + 1).as?(Array(Branch))
        when :concat
          args = term.args || return
          left = evaluate(args[0], nested, env, depth + 1).as?(String) || return
          right = evaluate(args[1], nested, env, depth + 1).as?(String) || return
          left + right if left.bytesize + right.bytesize <= 8192
        when :combine
          args = term.args || return
          negate = term.name == "negate"
          left = evaluate(args[0], nested && !negate, env, depth + 1).as?(Array(Branch))
          return left.try { |branches| @parser.negate(branches) } if negate
          right = evaluate(args[1], nested, env, depth + 1).as?(Array(Branch))
          # An unresolved alternative must not discard a known route or
          # become positive evidence when the whole expression is negated.
          left ||= [Branch.new(opaque: true)]
          right ||= [Branch.new(opaque: true)]
          @parser.combine(term.name, left, right, nested)
        when :native
          args = term.args || return
          if term.name.in?("method", "methods")
            args.map do |arg|
              verb = evaluate(arg, nested, env, depth + 1).as?(Verb) || return
              Branch.new(verb: verb.name)
            end
          elsif args.size == 1
            path = evaluate(args.first, nested, env, depth + 1).as?(String) || return
            [Branch.new(term.name == "path" ? nil : term.name, path)]
          end
        end
      end
    end
  end
end
