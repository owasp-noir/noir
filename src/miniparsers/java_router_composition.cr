require "./java_router_predicates"
require "./java_parameter_extractor_ts"

# Per Spring application. Only value summaries and names survive a file's
# parse. In particular a call in another file cannot retain a TSNode.
class Noir::JavaRouterComposition
  private alias TS = Noir::TreeSitter
  private alias Node = LibTreeSitter::TSNode
  private alias Predicates = Noir::JavaRouterPredicates
  private alias Branch = Predicates::Branch
  private alias Key = Tuple(String, String)
  private record Mount, parent : Key?, branches : Array(Branch)

  getter predicate_files = Set(String).new
  getter mount_files = Set(String).new
  getter router_files = [] of String
  getter argument_names = Set(String).new
  @factories = Factories.new
  @mounts = {} of Key => Array(Mount)
  @resolved = {} of Key => Array(Branch)

  PARAMETERIZED = /\bRouterFunction\s*(?:<[^;{}]*?>)?\s+([\w$]+)\s*\(\s*(?:final\s+)?(?:(?:java\.lang\.)?String\b|(?:java\.util\.)?List\s*<\s*(?:java\.lang\.)?String\s*>)/
  CANDIDATE     = Regex.union("RequestPredicate", "RouterFunction")
  PREDICATE     = /\bRequestPredicate\s+[\w$]+\s*(?:=|\()/
  MOUNT         = /(?:(?<![\w$])(?:nest|andNest)|\.\s*(?:path|add|andOther))\s*\(/
  # Inline builder lambdas cannot refer to a router factory in their
  # place. Skip their opening only, as the body can still mount a child.
  INLINE_BUILDER = /\G(?:(?<![\w$])nest|\.\s*path)\s*\(\s*(?:[\w$.]+\s*\(\s*)?(?:"(?:[^"\\]|\\.)*"|[\w$.]+)\s*\)?\s*,\s*\(?\s*[\w$]+\s*\)?\s*->/

  def self.mount_candidate?(content : String) : Bool
    offset = 0
    while match = MOUNT.match_at_byte_index(content, offset)
      inline = INLINE_BUILDER.match_at_byte_index(content, match.byte_begin(0)) || return true
      offset = inline.byte_end(0)
    end
    false
  end

  # The caller selects the owning project before looking up Java types.
  # A field and a no-arg method have different keys even with the same name.
  class Scope
    @package : String
    @imports = {} of String => String
    @static = {} of String => String

    def initialize(root : Node, @source : String)
      @package = Noir::TreeSitterJavaParameterExtractor.extract_package_name_from(root, @source)
      TS.each_named_child(root) do |node|
        next unless TS.node_type?(node, "import_declaration")
        text = TS.node_text(node, @source)
        if match = text.match(/\Aimport\s+(static\s+)?([\w$.]+)\.([\w$]+)\s*;/)
          if match[1]?
            @static[match[3]] = match[2]
          else
            @imports[match[3]] = "#{match[2]}.#{match[3]}"
          end
        end
      end
    end

    private def qualify(name : String) : String
      return name if name.includes?('.')
      @imports[name]? || (@package.empty? ? name : "#{@package}.#{name}")
    end

    def owner(node : Node) : String?
      names = [] of String
      while parent = TS.parent(node)
        if TS.java_node_type(parent).in?("class_declaration", "interface_declaration", "record_declaration")
          name = TS.field(parent, "name") || return
          names << TS.node_text(name, @source)
        end
        node = parent
      end
      return if names.empty?
      names << @package unless @package.empty?
      names.reverse!.join('.')
    end

    def enclosing_method(node : Node) : Node?
      while parent = TS.parent(node)
        return parent if TS.node_type?(parent, "method_declaration")
        return if TS.node_type?(parent, "class_body")
        node = parent
      end
    end

    def router(method : Node, allow_arguments = false) : Key?
      type = TS.field(method, "type") || return
      return unless TS.node_text(type, @source).matches?(/\A(?:(?:[\w$]+\.)*Supplier\s*<\s*)?(?:[\w$]+\.)*RouterFunction\b/)
      params = TS.field(method, "parameters") || return
      arity = TS.named_arg_count(params)
      return unless allow_arguments || arity.zero?
      name = TS.field(method, "name") || return
      {owner(method) || return, signature(TS.node_text(name, @source), arity)}
    end

    private def signature(name : String, arity : Int32) : String
      arity.zero? ? "#{name}()" : "#{name}(#{arity})"
    end

    # Parameters and local declarations shadow fields. Restrict locals
    # to preceding declarations in enclosing blocks.
    private def variable(node : Node, name : String, field_only : Bool) : Node?
      while parent = TS.parent(node)
        kind = TS.java_node_type(parent)
        if kind == "method_declaration" && !field_only
          if params = TS.field(parent, "parameters")
            TS.each_named_arg(params) do |param|
              id = TS.field(param, "name") || next
              next unless TS.node_text(id, @source) == name
              return param
            end
          end
        elsif kind == "class_body" || (kind == "block" && !field_only)
          TS.each_named_child(parent) do |decl|
            break if kind == "block" && LibTreeSitter.ts_node_start_byte(decl) >= LibTreeSitter.ts_node_start_byte(node)
            next unless TS.java_node_type(decl).in?("field_declaration", "local_variable_declaration")
            TS.each_named_child(decl) do |part|
              next unless TS.node_type?(part, "variable_declarator")
              id = TS.field(part, "name") || next
              next unless TS.node_text(id, @source) == name
              return part
            end
          end
          break if kind == "class_body"
        end
        node = parent
      end
      nil
    end

    getter source : String

    def formal_parameter?(node : Node, name : String) : Bool
      return false unless TS.node_type?(node, "identifier")
      declaration = variable(node, name, false)
      !!(declaration && TS.node_type?(declaration, "formal_parameter"))
    end

    def reference(node : Node, allow_arguments = false) : Key?
      case TS.java_node_type(node)
      when "method_invocation"
        args = TS.field(node, "arguments") || return
        arity = TS.named_arg_count(args)
        return unless allow_arguments || arity.zero?
        id = TS.field(node, "name") || return
        receiver = TS.field(node, "object")
        name = signature(TS.node_text(id, @source), arity)
      when "method_reference"
        return unless TS.named_arg_count(node) == 2
        receiver = TS.first_named_arg(node)
        id = LibTreeSitter.ts_node_named_child(node, 1_u32)
        name = TS.node_text(id, @source) + "()"
      when "field_access"
        id = TS.field(node, "field") || return
        receiver = TS.field(node, "object")
        name = TS.node_text(id, @source)
      when "identifier"
        name = TS.node_text(node, @source)
        if declaration = variable(node, name, false)
          return if TS.node_type?(declaration, "formal_parameter")
          if (parent = TS.parent(declaration)) && TS.node_type?(parent, "local_variable_declaration")
            return {owner(node) || return, "#{name}@#{LibTreeSitter.ts_node_start_byte(declaration)}"}
          end
          return {owner(node) || return, name}
        end
      else
        return
      end
      if receiver.nil?
        return {@static[name.partition('(')[0]]? || owner(node) || return, name}
      end
      text = TS.node_text(receiver, @source)
      return {owner(node) || return, name} if text == "this"
      if TS.node_type?(receiver, "object_creation_expression")
        type = TS.field(receiver, "type") || return
        text = TS.node_text(type, @source)
      elsif !text.rpartition('.')[2][0]?.try(&.uppercase?)
        declaration = variable(node, text.lchop("this."), text.starts_with?("this.")) || return
        declaration = TS.parent(declaration) || return if TS.node_type?(declaration, "variable_declarator")
        type = TS.field(declaration, "type") || return
        text = TS.node_text(type, @source)
      end
      {qualify(text), name}
    end
  end

  def add_predicates(root : Node, source : String, parser : Predicates, collect_arguments = false, scope = Scope.new(root, source))
    TS.walk(root) do |node|
      kind = TS.java_node_type(node)
      if collect_arguments
        case kind
        when "method_declaration"
          add_signature(node, scope)
        when "method_invocation"
          if (id = TS.field(node, "name")) && @argument_names.includes?(TS.node_text(id, source))
            add_router_call(node, scope, parser)
          end
        end
      end
      next unless kind.in?("method_declaration", "field_declaration", "local_variable_declaration")
      type = TS.field(node, "type") || next
      next unless TS.node_text(type, source).rpartition('.')[2] == "RequestPredicate"
      owner = scope.owner(node) || next
      if kind == "method_declaration"
        params = TS.field(node, "parameters") || next
        name = TS.field(node, "name") || next
        @factories.add_method(owner, TS.node_text(name, source), params, node, scope, parser)
      else
        modifiers = TS.first_named_arg(node) || next
        next unless TS.node_type?(modifiers, "modifiers") && TS.node_text(modifiers, source).matches?(/\bfinal\b/)
        TS.each_named_child(node) do |decl|
          next unless TS.node_type?(decl, "variable_declarator")
          name = TS.field(decl, "name") || next
          expr = TS.field(decl, "value") || next
          member = TS.node_text(name, source)
          member += "@#{LibTreeSitter.ts_node_start_byte(decl)}" if kind == "local_variable_declaration"
          @factories.add_field({owner, member}, expr, scope, parser)
        end
      end
    end
  end

  def bind(parser : Predicates, scope : Scope)
    return if @factories.empty?
    parser.lookup = ->(node : Node, nested : Bool) { @factories.lookup(node, nested, scope, parser) }
  end

  # Follow only the router operand, never references in the predicate or
  # in a handler. A supplier may be a method reference or a zero-arg lambda.
  def add_mounts(root : Node, source : String, parser : Predicates, scope = Scope.new(root, source), &path : String -> String?)
    bind(parser, scope)
    links = [] of Tuple(UInt32, Key, Mount)
    TS.walk(root) do |node|
      if !@argument_names.empty? && TS.node_type?(node, "method_declaration")
        add_signature(node, scope)
      end
      next unless TS.node_type?(node, "method_invocation")
      name = TS.field(node, "name") || next
      registration = TS.node_text(name, source)
      if @argument_names.includes?(registration)
        add_router_call(node, scope, parser)
      end
      next unless registration.in?("nest", "andNest", "path", "and", "andOther", "add")
      args = TS.field(node, "arguments") || next
      index = registration.in?("nest", "andNest", "path") ? 1_u32 : 0_u32
      next unless TS.named_arg_count(args) == index + 1
      targets = [LibTreeSitter.ts_node_named_child(args, index)]
      if registration.in?("andNest", "and", "andOther") && (left = TS.field(node, "object"))
        targets << left
      end
      targets.each do |target|
        if TS.node_type?(target, "lambda_expression")
          params = TS.field(target, "parameters") || next
          next unless TS.node_text(params, source).matches?(/\A\(\s*\)\z/)
          target = TS.field(target, "body") || next
        end
        next unless TS.java_node_type(target).in?("method_invocation", "method_reference")
        key = scope.reference(target) || next
        method = scope.enclosing_method(node) || next
        type = TS.field(method, "type") || next
        next unless TS.node_text(type, source).includes?("RouterFunction")
        branches = enclosing_prefixes(node, target, source, parser, &path) || next
        links << {LibTreeSitter.ts_node_start_byte(target), key, Mount.new(scope.router(method), branches)}
      end
    end
    # An outer invocation is visited before its receiver in a fluent chain.
    links.sort_by!(&.[0]).each { |_, key, link| (@mounts[key] ||= [] of Mount) << link }
  end

  # A later chained nest contains its predecessor as the receiver,
  # never as a nested route. Compare argument starts to exclude it.
  private def enclosing_prefixes(node : Node, target : Node, source : String, parser : Predicates, &path : String -> String?) : Array(Branch)?
    branches = [Branch.new]
    current = node
    while TS.java_node_type(current) != "method_declaration"
      if TS.node_type?(current, "method_invocation") && (id = TS.field(current, "name")) &&
         (actual = TS.field(current, "arguments")) && TS.named_arg_count(actual) == 2 &&
         LibTreeSitter.ts_node_start_byte(actual) < LibTreeSitter.ts_node_start_byte(target)
        case TS.node_text(id, source)
        when "nest", "andNest"
          outer = parser.prefixes(LibTreeSitter.ts_node_start_byte(actual).to_i) || return
          branches = Predicates.nest(outer, branches)
        when "path"
          first = TS.first_named_arg(actual) || return
          prefix = path.call(TS.node_text(first, source)) || return
          branches = Predicates.nest([Branch.new(path: prefix)], branches)
        end
      end
      current = TS.parent(current) || break
    end
    branches
  end

  # With no other file contributing predicates or routers we can collect
  # all summaries on the tree used to read the routes themselves.
  getter deferred_file : String?

  def defer_single_file? : Bool
    return false if @argument_names.empty? || @router_files.size != 1
    file = @router_files.first
    return false unless @predicate_files.all? { |path| path == file }
    @deferred_file = file
    true
  end

  def empty? : Bool
    !@deferred_file && @mounts.empty? && @factories.empty? && @calls.empty?
  end

  def mounts? : Bool
    !@mounts.empty?
  end

  # Only no-argument factories are targets. Independently registered
  # beans keep their original endpoint in addition to mounted variants.
  def prefixes(scope : Scope, root : Node, source : String, byte : Int32) : Array(Branch)?
    node = LibTreeSitter.ts_node_named_descendant_for_byte_range(root, byte.to_u32, (byte + 1).to_u32)
    method = scope.enclosing_method(node) || return
    key = scope.router(method) || return
    return unless @mounts.has_key?(key)
    choices = resolve(key, Set(Key).new) || return
    if (modifiers = TS.first_named_arg(method)) && TS.node_type?(modifiers, "modifiers") &&
       TS.node_text(modifiers, source).matches?(/@(?:[\w$]+\.)*Bean\b/)
      return [Branch.new] + choices
    end
    choices
  end

  private def resolve(key : Key, visiting : Set(Key)) : Array(Branch)?
    if cached = @resolved[key]?
      return cached
    end
    links = @mounts[key]? || return [Branch.new]
    return if visiting.size >= Predicates::MAX_DEPTH || !visiting.add?(key)
    result = [] of Branch
    links.each do |link|
      if parent = link.parent
        outer = resolve(parent, visiting) || return
        result.concat(Predicates.nest(outer, link.branches))
      else
        result.concat(link.branches)
      end
      return if result.size > Predicates::MAX_BRANCHES
    end
    visiting.delete(key)
    @resolved[key] = result.uniq!
  end
end

require "./java_router_factories"

require "./java_router_arguments"
