module Noir::TreeSitterJavaRouteExtractor
  # Meta mappings may outlive their source tree. Keep only resolved values
  # and the names needed to interpret arguments in the controller file.
  private def with_mapping_aliases(mapping : ClassMapping, decl : LibTreeSitter::TSNode,
                                   source : String, constants : Hash(String, String), owner : String,
                                   parent : String, parent_aliases : Hash(String, String)?, distance : Int32) : ClassMapping
    body = Noir::TreeSitter.field(decl, "body")
    aliases = Hash(String, String).new
    if body
      Noir::TreeSitter.each_named_child(body) do |member|
        next unless Noir::TreeSitter.node_type?(member, "annotation_type_element_declaration")
        field = Noir::TreeSitter.field(member, "name") || next
        name = Noir::TreeSitter.node_text(field, source)
        each_annotation(member, source) do |ann_name, args, _, qualified|
          next unless ann_name == "AliasFor" && args
          next unless qualified.in?("AliasFor", "org.springframework.core.annotation.AliasFor")
          target = mapping_alias_target(args, name, source, constants, owner, parent, parent_aliases) || next
          aliases[name] = target
          if default = Noir::TreeSitter.field(member, "value")
            mapping = override_mapping(mapping, target, default, source, constants, owner)
          end
        end
      end
    end
    ClassMapping.new(mapping.paths, mapping.verbs, mapping.params, mapping.prefix_unresolved?, aliases.empty? ? nil : aliases, distance)
  end

  private def mapping_alias_target(args : LibTreeSitter::TSNode, name : String, source : String,
                                   constants : Hash(String, String), owner : String, parent : String,
                                   parent_aliases : Hash(String, String)?) : String?
    annotation_type = nil
    target = name
    Noir::TreeSitter.each_named_arg(args) do |pair|
      key = Noir::TreeSitter.field(pair, "key") || next
      value = Noir::TreeSitter.field(pair, "value") || next
      case Noir::TreeSitter.node_text(key, source)
      when "annotation"
        next unless Noir::TreeSitter.node_type?(value, "class_literal")
        type = Noir::TreeSitter.first_named_arg(value) || next
        annotation_type = Noir::TreeSitter.node_text(type, source)
      when "attribute", "value"
        target = resolve_string_value(value, source, constants, owner) || return
      end
    end
    return target if annotation_type.in?("RequestMapping", "org.springframework.web.bind.annotation.RequestMapping")
    # Follow only aliases actually exposed by the immediate parent.
    return unless annotation_type == parent && parent_aliases
    parent_aliases[target]?
  end

  private def apply_mapping_aliases(mapping : ClassMapping, aliases : Hash(String, String), args : LibTreeSitter::TSNode,
                                    source : String, constants : Hash(String, String), owner : String) : ClassMapping
    Noir::TreeSitter.each_named_arg(args) do |arg|
      if Noir::TreeSitter.node_type?(arg, "element_value_pair")
        key = Noir::TreeSitter.field(arg, "key") || next
        name = Noir::TreeSitter.node_text(key, source)
        value = Noir::TreeSitter.field(arg, "value") || next
      else
        name = "value"
        value = arg
      end
      target = aliases[name]? || name
      mapping = override_mapping(mapping, target, value, source, constants, owner)
    end
    mapping
  end

  private def override_mapping(mapping : ClassMapping, target : String, value : LibTreeSitter::TSNode,
                               source : String, constants : Hash(String, String), owner : String) : ClassMapping
    case target
    when "path", "value"
      paths = [] of String
      collect_string_values(value, source, constants, paths, owner)
      unresolved = paths.empty? && !empty_path_array?(value)
      ClassMapping.new(paths.uniq!, mapping.verbs, mapping.params, unresolved)
    when "method"
      verbs = [] of String
      collect_mapping_verbs(value, source, verbs)
      ClassMapping.new(mapping.paths, verbs.uniq!, mapping.params, mapping.prefix_unresolved?)
    when "params", "headers"
      kind = target == "params" ? "query" : "header"
      expressions = [] of String
      collect_string_values(value, source, constants, expressions, owner)
      params = mapping.params.reject { |param| param.param_type == kind }
      expressions.uniq!.each do |expression|
        if param = condition_param(expression, kind)
          params << param
        end
      end
      ClassMapping.new(mapping.paths, mapping.verbs, params, mapping.prefix_unresolved?)
    else
      mapping
    end
  end
end
