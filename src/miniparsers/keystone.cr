require "./js_route_imports"
require "./js_handler_table"

module Noir::Keystone
  extend self
  alias Node = LibTreeSitter::TSNode
  record Config, graphql : String?, ui : String?, line : Int32
  PACKAGE      = "@keystone-6/core"
  DESTRUCTURED = /(?:const|let|var)\s*\{([^{}]*)\}\s*=\s*require\s*\(\s*['"]@keystone-6\/core['"]\s*\)/

  def extract(source : String, path : String) : Array(Config)
    configs = [] of Config
    factories = config_imports(source)
    return configs if factories.empty?
    JSHandlerTable.each_module_call(source, path, false) do |call, bindings|
      fn = TreeSitter.field(call, "function") || next
      callee = bindings.static_callee(fn) || next
      next unless factories.includes?(callee)
      args = TreeSitter.field(call, "arguments") || next
      arg = TreeSitter.first_named_arg(args) || next
      options = bindings.resolve_value(arg)
      next unless TreeSitter.node_type(options) == "object"
      graphql = mount(options, "graphql", "path", "/api/graphql", bindings, source)
      ui = mount(options, "ui", "basePath", "/", bindings, source)
      configs << Config.new(graphql, ui, TreeSitter.node_start_row(call) + 1)
    end
    configs
  end

  private def config_imports(source)
    names = Set(String).new
    code = JSLiteralScanner.blank_comments(source)
    mask = JSLiteralScanner.blank_literals(code)
    JSRouteImports.each(code, mask) do |name, package, member|
      next unless package == PACKAGE
      names << name if member == "config"
      names << "#{name}.config" unless member
    end
    code.scan(DESTRUCTURED) do |match|
      next if JSRouteImports::UNKNOWN_MEMBER.match_at_byte_index(code, match.byte_end(0))
      next if mask.byte_at(match.byte_begin(0)) == ' '.ord
      match[1].split(',').each do |field|
        if binding = /\A\s*config(?:\s*:\s*([\w$]+))?\s*\z/.match(field)
          names << (binding[1]? || "config")
        end
      end
    end
    names
  end

  private def mount(options, section, key, default, bindings, source) : String?
    value = option_value(options, section, bindings, source) || return default
    config = bindings.resolve_value(value)
    return unless TreeSitter.node_type(config) == "object"
    if section == "ui" && (disabled = option_value(config, "isDisabled", bindings, source))
      return unless TreeSitter.node_type(bindings.resolve_value(disabled)) == "false"
    end
    node = option_value(config, key, bindings, source) || return default
    path = bindings.literal(node) || return
    return "/" if section == "ui" && path.empty?
    path if path.starts_with?('/')
  end

  # An unresolved spread or computed key may override earlier fields.
  # Keep that node as an unknown value so defaults only apply to absent keys.
  private def option_value(object : Node, name : String, bindings, source : String) : Node?
    result = nil
    TreeSitter.each_named_arg(object) do |field|
      case TreeSitter.node_type(field)
      when "pair"
        key = TreeSitter.field(field, "key") || next
        property = if TreeSitter.node_type(key) == "computed_property_name"
                     TreeSitter.first_named_arg(key).try { |expr| bindings.literal(expr) }
                   else
                     TreeSitter.node_text(key, source).strip('"').strip('\'')
                   end
        if !property
          result = field
        elsif property == name
          result = TreeSitter.field(field, "value")
        end
      when "shorthand_property_identifier"
        result = field if TreeSitter.node_text(field, source) == name
      when "spread_element"
        result = field
      end
    end
    result
  end
end
