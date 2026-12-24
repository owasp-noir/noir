require "../../../models/analyzer"
require "../../../miniparsers/ruby_source_index"
require "../../engines/ruby_engine"
require "../specification/graphql_sdl_parser"

module Analyzer::Ruby
  # graphql-ruby (code-first GraphQL). The schema lives in Ruby classes, not
  # SDL: `class AppSchema < GraphQL::Schema` binds `query Types::QueryType`
  # (and mutation/subscription), and each root type declares
  # `field :post, PostType do argument :id, ID end`, or delegates to a
  # `resolver:` / `mutation:` class that declares its own `argument`s. Each
  # root field becomes one endpoint in the shape the SDL analyzers emit.
  #
  # Index lexical declarations first, then resolve roots, resolvers and
  # mixins by constant name across files.
  class Graphql < RubyEngine
    analyzer_for "ruby_graphql"

    TAG_SOURCE = "ruby_graphql_analyzer"

    # A file carries something this analyzer reads only if it names
    # graphql-ruby, declares a field/argument, or routes to a GraphQL
    # controller.
    FILE_GATE_RE = Regex.union("GraphQL::", "graphql#", "field", "argument", "implements", "include", "graphql_name")
    alias Argument = Noir::RubySourceIndex::Argument
    alias Call = Noir::RubySourceIndex::Call

    ROOT_KINDS     = {"query" => "Query", "mutation" => "Mutation", "subscription" => "Subscription"}
    FALLBACK_ROOTS = {
      "QueryType" => "Query", "Query" => "Query",
      "MutationType" => "Mutation", "Mutation" => "Mutation",
      "SubscriptionType" => "Subscription", "Subscription" => "Subscription",
    }

    # Ruby class names graphql-ruby maps to built-in scalars.
    SCALAR_ALIASES = {"Integer" => "Int"}

    alias Arg = NamedTuple(name: String, type: String)

    private record Field, name : String, type : String, args : Array(Arg), resolver : String?,
      connection : Bool?, path : String, line : Int32

    # A field whose return type is a `*Connection` gets these four arguments.
    CONNECTION_ARGS = [{name: "after", type: "String"}, {name: "before", type: "String"},
                       {name: "first", type: "Int"}, {name: "last", type: "Int"}]

    # `include GraphQL::Types::Relay::HasNodeField` / `HasNodesField` (or the
    # legacy `add_field GraphQL::Types::Relay::NodeField`) add these fields.
    RELAY_NODE_FIELDS = {
      "HasNodeField"  => {"node", [{name: "id", type: "ID!"}], "Node"},
      "HasNodesField" => {"nodes", [{name: "ids", type: "[ID!]!"}], "[Node]!"},
      "NodeField"     => {"node", [{name: "id", type: "ID!"}], "Node"},
      "NodesField"    => {"nodes", [{name: "ids", type: "[ID!]!"}], "[Node]!"},
    }

    # One class/module body. A constant re-opened in several files gets one
    # Unit per opening; resolution merges them.
    private class Unit
      getter name : String
      getter nesting : Array(String)
      getter superclass : String?
      getter path : String
      getter fields = [] of Field
      getter args = [] of Arg
      getter includes = [] of Tuple(String, Int32)
      getter roots = {} of String => String
      property graphql_name : String?
      property type : Argument?

      def initialize(@name, @nesting, @superclass, @path)
      end
    end

    @units = {} of String => Array(Unit)
    @by_last_segment = {} of String => Array(String)

    def analyze
      parsed = ordered_scan_files(get_files_by_extension(".rb")) do |path|
        next if ruby_non_production_path?(path)
        content = read_file_content(path)
        next unless content_matches?(content, FILE_GATE_RE)
        parse_file(path, content)
      end

      mount = nil.as(String?)
      parsed.each do |units, file_mount|
        units.each { |unit| (@units[unit.name] ||= [] of Unit) << unit }
        mount ||= file_mount
      end
      @units.each_key { |name| (@by_last_segment[name.split("::").last] ||= [] of String) << name }
      # All schemas in the scan share a single mount path.
      mount = mount ? "/#{mount.lstrip('/')}" : Specification::GraphqlSdlParser::DEFAULT_GRAPHQL_PATH

      seen = Set(String).new
      root_types.each do |kind, type_name|
        fields_of(type_name, Set(String).new).each do |field, owner|
          endpoint = build_endpoint(field, owner, kind, type_name, mount)
          @result << endpoint if seen.add?(endpoint.url)
        end
      end
      @result
    end

    # {root kind, qualified class name} from every `< GraphQL::Schema` class,
    # or from conventionally named root classes when no schema class exists.
    private def root_types : Array(Tuple(String, String))
      roots = [] of Tuple(String, String)
      @units.each_value do |units|
        units.each do |unit|
          next unless unit.superclass.try(&.lchop("::")) == "GraphQL::Schema"
          unit.roots.each do |kind, ref|
            resolve(ref, unit.nesting).try { |name| roots << {kind, name} }
          end
        end
      end
      return roots.uniq unless roots.empty?

      @units.each do |name, units|
        kind = FALLBACK_ROOTS[name.split("::").last]?
        roots << {kind, name} if kind && units.any? { |unit| !unit.fields.empty? || !unit.includes.empty? }
      end
      roots
    end

    private def parse_file(path : String, content : String) : Tuple(Array(Unit), String?)?
      index = Noir::RubySourceIndex.parse(content)
      units = index.scopes.map do |scope|
        Unit.new(scope.name, scope.nesting, scope.superclass.presence, path)
      end
      fields = {} of Int32 => Field
      mount = nil.as(String?)
      index.calls.each_with_index do |call, id|
        next if call.in_method || !call.receiver.empty?
        first = call.arguments.first? || next
        if call.name.in?("get", "post", "put", "patch", "delete", "match")
          path_arg = first.kind == "pair" ? first.elements.first? : first
          target = first.kind == "pair" ? first.elements.last? : call.keyword("to")
          mount ||= path_arg.try(&.value) if target.try(&.value).try(&.matches?(/\A(?:\w+\/)*graphql#\w+\z/))
          next
        end
        scope = call.scope || next
        unit = units[scope]
        case call.name
        when "field"
          if field = parse_field(call, path)
            unit.fields << field
            fields[id] = field
          end
        when "argument"
          if arg = parse_argument(call)
            parent = call.ancestors.reverse_each.find { |ancestor| index.calls[ancestor].name == "field" }
            if parent
              fields[parent]?.try(&.args.<<(arg))
            else
              unit.args << arg
            end
          end
        when "include", "implements", "add_field"
          call.arguments.each do |ref|
            unit.includes << {ref.text, call.line} if ref.kind.in?("constant", "scope_resolution")
          end
        when "graphql_name"
          unit.graphql_name = first.value
        when "query", "mutation", "subscription"
          unit.roots[ROOT_KINDS[call.name]] = first.text if first.kind.in?("constant", "scope_resolution")
        when "type"
          unit.type ||= first
        end
      end
      {units, mount} unless units.empty? && mount.nil?
    end

    private def type_argument(call : Call) : Argument?
      call.keyword("type") || call.arguments[1]?.try { |arg| arg unless arg.kind.in?("pair", "hash") }
    end

    private def parse_field(call : Call, path : String) : Field?
      name = wire_name(call) || return
      resolver = (call.keyword("resolver") || call.keyword("mutation") || call.keyword("subscription")).try(&.text)
      expr = type_argument(call)
      expr = nil if resolver && expr.try(&.kind) == "string"
      type = expr ? graphql_type(expr, call.keyword("null").try(&.kind) == "false") : ""
      connection = call.keyword("connection").try(&.kind.==("true"))
      Field.new(name, type, [] of Arg, resolver, connection, path, call.line)
    end

    private def parse_argument(call : Call) : Arg?
      name = wire_name(call) || return
      expr = type_argument(call) || return
      required = call.keyword("required").try(&.kind)
      {name: name, type: graphql_type(expr, required.nil? || required == "true")}
    end

    private def wire_name(call : Call) : String?
      name = call.arguments.first?.try(&.value) || return
      call.keyword("camelize").try(&.kind) == "false" ? name : camelize(name)
    end

    # graphql-ruby's `Member::BuildType.camelize`: `user_ID` → `userId`,
    # `_secret_key` → `_secretKey`.
    private def camelize(name : String) : String
      return name if name == "_" || !name.includes?('_')
      camelized = name.split('_').join(&.capitalize)
      camelized = camelized.sub(0, camelized[0].downcase) unless camelized.empty?
      "#{"_" * (name.size - name.lstrip('_').size)}#{camelized}"
    end

    # Ruby type expression → GraphQL type string: `[Types::PostType]` →
    # `[Post!]`, `String` + required → `String!`.
    private def graphql_type(expr : Argument, non_null : Bool) : String
      type = if expr.kind == "array" && (element = expr.elements.first?)
               nullable = expr.elements.any? do |arg|
                 arg.kind == "pair" && arg.elements.first?.try(&.text) == "null" && arg.elements.last?.try(&.kind) == "true"
               end
               "[#{graphql_type(element, !nullable)}]"
             else
               graphql_name_of(expr.text)
             end
      non_null ? "#{type}!" : type
    end

    private def graphql_name_of(expr : String) : String
      expr = expr.strip.delete('"').delete('\'')
      return "#{graphql_name_of(expr.rchop(".connection_type"))}Connection" if expr.ends_with?(".connection_type")
      last = expr.split("::").last
      SCALAR_ALIASES[last]? || default_graphql_name(last)
    end

    # graphql-ruby's `default_graphql_name`: the class name minus a `Type`
    # suffix.
    private def default_graphql_name(class_name : String) : String
      last = class_name.split("::").last
      last.ends_with?("Type") && last != "Type" ? last.rchop("Type") : last
    end

    private def graphql_name_for(name : String) : String
      @units[name]?.try &.each { |unit| unit.graphql_name.try { |gname| return gname } }
      default_graphql_name(name)
    end

    # Fields of `name`, its included modules and its superclasses, each with
    # the unit that declared it (for resolving its `resolver:` reference).
    private def fields_of(name : String, visited : Set(String)) : Array(Tuple(Field, Unit))
      result = [] of Tuple(Field, Unit)
      return result unless visited.add?(name)
      (@units[name]? || [] of Unit).each do |unit|
        unit.fields.each { |field| result << {field, unit} }
        unit.includes.each do |ref, line|
          if node = RELAY_NODE_FIELDS[ref.split("::").last]?
            result << {Field.new(node[0], node[2], node[1], nil, false, unit.path, line), unit}
          elsif included = resolve(ref, unit.nesting)
            result.concat(fields_of(included, visited))
          end
        end
        parent_of(unit).try { |parent| result.concat(fields_of(parent, visited)) }
      end
      result
    end

    # Every unit of `name` and of its superclasses, nearest first.
    private def ancestors(name : String, visited = Set(String).new) : Array(Unit)
      return [] of Unit unless visited.add?(name)
      (@units[name]? || [] of Unit).flat_map do |unit|
        parent = parent_of(unit)
        [unit] + (parent ? ancestors(parent, visited) : [] of Unit)
      end
    end

    # Arguments a resolver/mutation class declares, superclasses included.
    private def args_of(name : String) : Array(Arg)
      ancestors(name).flat_map(&.args)
    end

    private def relay_classic?(name : String) : Bool
      ancestors(name).any?(&.superclass.try(&.ends_with?("RelayClassicMutation")))
    end

    # A resolver's `type Types::PostType, null: false`, superclasses included.
    private def resolver_type(name : String) : String?
      ancestors(name).each { |unit| unit.type.try { |type| return graphql_type(type, false) } }
      nil
    end

    private def parent_of(unit : Unit) : String?
      unit.superclass.try { |ref| resolve(ref, unit.nesting) }
    end

    # Ruby constant lookup, approximated: the lexical nesting first, then the
    # top level, then any class whose qualified name ends with `ref` (Rails
    # autoloading makes `Types::Foo` reachable from anywhere).
    private def resolve(ref : String, nesting : Array(String)) : String?
      return ref.lchop("::") if ref.starts_with?("::") && @units.has_key?(ref.lchop("::"))
      ref = ref.lchop("::")
      nesting.each do |scope|
        candidate = "#{scope}::#{ref}"
        return candidate if @units.has_key?(candidate)
      end
      return ref if @units.has_key?(ref)
      suffix = "::#{ref}"
      @by_last_segment[ref.split("::").last]?.try &.find(&.ends_with?(suffix))
    end

    private def build_endpoint(field : Field, owner : Unit, kind : String, root : String, mount : String) : Endpoint
      args = field.args.dup
      return_type = field.type
      if (ref = field.resolver) && (resolver = resolve(ref, owner.nesting))
        if relay_classic?(resolver)
          # RelayClassicMutation wraps its arguments in one `input` object.
          gname = graphql_name_for(resolver)
          args.unshift({name: "input", type: "#{gname}Input!"})
          return_type = "#{gname}Payload" if return_type.empty?
        else
          args = args_of(resolver) + args
          return_type = resolver_type(resolver) || "" if return_type.empty?
        end
      end
      connection = field.connection
      if connection.nil?
        base = return_type.delete("[]!")
        connection = base.ends_with?("Connection") && base != "Connection"
      end
      args.concat(CONNECTION_ARGS) if connection

      Specification::GraphqlSdlParser.field_endpoint(field.path, field.line, kind, field.name, args.uniq(&.[:name]),
        return_type, TAG_SOURCE, mount, graphql_name_for(root))
    end
  end
end
