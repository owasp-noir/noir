require "./java_parameter_extractor_ts"
require "./jvm_ts_helpers"
require "./entry_point_syntax"

module Noir
  # Only provider classes export services. Annotations on a service
  # interface are used when an implementation actually publishes it.
  class Dubbo
    include JvmTsHelpers::Modifiers
    alias TS = TreeSitter
    alias Node = LibTreeSitter::TSNode
    alias Java = TreeSitterJavaParameterExtractor
    alias AST = EntryPointSyntax

    record Mapping, paths : Array(String), verbs : Array(String), enabled : Bool
    record Input, name : String, wire_name : String, kind : String?
    record Operation, name : String, inputs : Array(Input), line : Int32, mapping : Mapping?, override : Bool
    record Service, name : String, provider : Bool, mapping : Mapping?, methods : Array(Operation)

    SERVICE = "org.apache.dubbo.config.annotation."
    REST    = "org.apache.dubbo.remoting.http12.rest."
    TYPES   = {"PathVariable" => "path", "Header" => "header", "Cookie" => "cookie",
               "Param" => "query", "Body" => "json", "Form" => "form", "Part" => "file"}

    def initialize(@source : String)
      @imports = [] of Java::ImportDecl
      @package = ""
    end

    def services : Array(Service)
      result = [] of Service
      TS.parse_java(@source) do |root|
        @imports = Java.extract_imports_from(root, @source)
        @package = Java.extract_package_name_from(root, @source)
        TS.each_named_child(root) do |decl|
          case TS.node_type(decl)
          when "class_declaration"
            service = find_annotation(decl, SERVICE + "DubboService") || find_annotation(decl, SERVICE + "Service") || next
            next if option(service, "export").try { |value| text(value) == "false" }
            name = service_name(decl, service) || next
            provider = true
          when "interface_declaration"
            name = qualified(AST.field_text(decl, "name", @source))
            provider = false
          else
            next
          end
          body = TS.field(decl, "body") || next
          methods = [] of Operation
          TS.each_named_child(body) do |method|
            next unless TS.node_type(method) == "method_declaration"
            modifiers = find_modifiers(method)
            next if modifiers && modifier?(modifiers, "static", "private", "protected")
            next if provider && !(modifiers && modifier?(modifiers, "public"))
            inputs = [] of Input
            if params = TS.field(method, "parameters")
              TS.each_named_arg(params) do |param|
                next unless TS.node_type(param) == "formal_parameter"
                inputs << input(param)
              end
            end
            methods << Operation.new(AST.field_text(method, "name", @source), inputs,
              TS.node_start_row(method) + 1, mapping(method), !!modifiers.try { |node| text(node).includes?("@Override") })
          end
          result << Service.new(name, provider, mapping(decl), methods)
        end
      end
      result
    end

    private def modifier?(node, *names)
      LibTreeSitter.ts_node_child_count(node).times do |i|
        return true if names.includes?(TS.node_type(LibTreeSitter.ts_node_child(node, i.to_u32)))
      end
      false
    end

    private def service_name(decl, service) : String?
      if node = option(service, "interfaceName")
        return literal(node).try { |value| value unless value.empty? }
      end
      if node = option(service, "interfaceClass")
        raw = text(node).rchop?(".class") || return
      else
        interfaces = TS.field(decl, "interfaces") || return
        types = TS.first_named_arg(interfaces) || return
        return unless TS.named_arg_count(types) == 1
        raw = text(TS.first_named_arg(types) || return).partition('<')[0]
      end
      imported = @imports.find { |imp| !imp.wildcard? && imp.path.ends_with?(".#{raw}") }
      imported.try(&.path) || qualified(raw)
    end

    private def qualified(name)
      @package.empty? || name.includes?('.') ? name : "#{@package}.#{name}"
    end

    private def mapping(decl) : Mapping?
      ann = find_annotation(decl, REST + "Mapping") || return
      enabled = option(ann, "enabled").try { |value| text(value) } != "false"
      path = option(ann, "path") || option(ann, "value")
      paths = values(path).compact_map { |node| literal(node) }
      methods = option(ann, "method")
      verbs = values(methods).map { |node| text(node).rpartition('.')[2] }
      verbs.select! { |verb| verb.in?("GET", "POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS", "TRACE") }
      # Do not substitute defaults for unresolved expressions.
      enabled = false if (path && paths.empty?) || (methods && verbs.empty?)
      Mapping.new(paths, verbs, enabled)
    end

    private def input(param)
      name = AST.field_text(param, "name", @source)
      ann = find_annotation(param, REST + "Param") || return Input.new(name, name, nil)
      wire_name = option(ann, "value").try { |value| literal(value) } || name
      kind = option(ann, "type").try { |node| text(node).rpartition('.')[2] } || "Param"
      Input.new(name, wire_name.empty? ? name : wire_name, TYPES[kind]?)
    end

    private def find_annotation(decl, qualified) : Node?
      modifiers = find_modifiers(decl) || return
      package, _, simple = qualified.rpartition('.')
      TS.each_named_child(modifiers) do |ann|
        next unless TS.node_type(ann).in?("annotation", "marker_annotation")
        written = AST.field_text(ann, "name", @source)
        return ann if written == qualified
        next unless written == simple
        return ann if @imports.any? { |imp| imp.wildcard? ? imp.path == package : imp.path == qualified }
      end
      nil
    end

    private def option(ann, key) : Node?
      args = TS.field(ann, "arguments") || return
      TS.each_named_arg(args) do |arg|
        if TS.node_type(arg) == "element_value_pair"
          return TS.field(arg, "value") if AST.field_text(arg, "key", @source) == key
        elsif key == "value"
          return arg
        end
      end
      nil
    end

    private def values(node)
      result = [] of Node
      if node
        if TS.node_type(node) == "element_value_array_initializer"
          TS.each_named_arg(node) { |value| result << value }
        else
          result << node
        end
      end
      result
    end

    private def literal(node)
      JavaStringLiteral.resolve(node, @source) { nil }
    end

    private def text(node)
      TS.node_text(node, @source)
    end
  end
end
