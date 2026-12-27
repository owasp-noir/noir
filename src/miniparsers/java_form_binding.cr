module Noir
  module TreeSitterJavaParameterExtractor
    # Only data is retained. Advice rules can outlive the syntax tree.
    record BinderRule, owner : String?, packages : Array(String)?, targets : Array(String),
      denied : FieldPatterns? = nil, allowed : FieldPatterns? = nil,
      declarative : Bool? = nil, direct : Bool? = nil

    # Advice runs first. Each setter replaces its own setting, including
    # when passed an empty list. Other settings stay in effect.
    private struct FormBinding
      @allowed : FieldPatterns?
      @denied : FieldPatterns?
      getter? direct = false
      @declarative = false

      def apply(rule : BinderRule) : Nil
        @allowed = rule.allowed if rule.allowed
        @denied = rule.denied if rule.denied
        @direct = rule.direct == true unless rule.direct.nil?
        @declarative = rule.declarative == true unless rule.declarative.nil?
      end

      def disabled? : Bool
        allowed = @allowed
        @declarative && (allowed.nil? || allowed.empty?)
      end

      def excludes?(name : String) : Bool
        allowed = @allowed
        return true if allowed && !allowed.empty? && !allowed.matches?(name)
        denied = @denied
        return false if denied.nil? || denied.empty?
        # Spring matches denied paths case-insensitively. Reuse the
        # original string for already lowercase ASCII property names.
        name.each_byte do |byte|
          return denied.matches?(name.downcase) if byte >= 128 || ('A'.ord <= byte <= 'Z'.ord)
        end
        denied.matches?(name)
      end
    end

    private def form_binding(rules : Array(BinderRule)?, owner : String, alias_name : String?, type_name : String, unknown_attribute : Bool) : FormBinding
      binding = FormBinding.new
      return binding if rules.nil? || rules.empty?
      attribute = alias_name.presence || default_model_attribute_name(type_name) unless unknown_attribute
      rules.each do |rule|
        next if rule.owner && rule.owner != owner
        next unless rule.targets.empty? || (attribute && rule.targets.includes?(attribute))
        binding.apply(rule)
      end
      binding
    end

    # Match package boundaries, including descendant packages.
    def binders_for_file(advice : Array(BinderRule)?, package_name : String, local : Array(BinderRule)) : Array(BinderRule)
      return local if advice.nil? || advice.empty?
      selected = advice.select do |rule|
        packages = rule.packages
        packages.nil? || packages.empty? || packages.any? { |base| package_name == base || package_name.starts_with?("#{base}.") }
      end
      selected.concat(local)
    end

    def binder_rules_from(root : LibTreeSitter::TSNode, source : String, constants : Hash(String, String), advice = false) : Array(BinderRule)
      rules = [] of BinderRule
      return rules unless source.includes?("InitBinder")
      walk_class_containers(root) do |decl|
        name = Noir::TreeSitter.field(decl, "name") || next
        owner = Noir::TreeSitter.node_text(name, source)
        advice_ann = annotation_node_on(decl, source, "ControllerAdvice") || annotation_node_on(decl, source, "RestControllerAdvice")
        if advice
          next unless advice_ann
          packages = advice_packages(advice_ann, source, constants, owner) || next
          rule_owner = nil
        else
          next if advice_ann
          packages = nil
          rule_owner = owner
        end
        body = Noir::TreeSitter.field(decl, "body") || next
        Noir::TreeSitter.each_named_child(body) do |method|
          next unless Noir::TreeSitter.node_type(method) == "method_declaration"
          ann = annotation_node_on(method, source, "InitBinder") || next
          receiver = binder_parameter(method, source) || next
          targets = [] of String
          if target = annotation_value(ann, source)
            targets = binder_names(target, source, constants, owner) || next
          end
          each_binder_call(method, source, receiver) do |setter, args|
            case setter
            when "setDisallowedFields"
              denied = binder_values(args, source, constants, owner, partial: true) || [] of String
              rules << BinderRule.new(rule_owner, packages, targets, denied: FieldPatterns.new(denied.map!(&.downcase)))
            when "initDirectFieldAccess"
              rules << BinderRule.new(rule_owner, packages, targets, direct: true)
            when "initBeanPropertyAccess"
              rules << BinderRule.new(rule_owner, packages, targets, direct: false)
            when "setDeclarativeBinding"
              flag = Noir::TreeSitter.first_named_arg(args) || next
              rules << BinderRule.new(rule_owner, packages, targets, declarative: binding_boolean(flag, source))
            when "setAllowedFields"
              # An incomplete allow list cannot safely exclude other properties.
              allowed = binder_values(args, source, constants, owner) || ["*"]
              rules << BinderRule.new(rule_owner, packages, targets, allowed: FieldPatterns.new(allowed))
            end
          end
        end
      end
      rules
    end

    # Never turn an unresolved target or selector into a global rule.
    private def advice_packages(ann, source, constants, owner) : Array(String)?
      packages = [] of String
      scoped = false
      each_binding_argument(ann, source) do |key, val|
        next if key == "name"
        next if Noir::TreeSitter.node_type(val) == "element_value_array_initializer" && !Noir::TreeSitter.first_named_arg(val)
        scoped = true
        next unless key == "value" || key == "basePackages"
        names = binder_names(val, source, constants, owner)
        packages.concat(names) if names
      end
      packages unless scoped && packages.empty?
    end

    private def binder_names(node, source, constants, owner) : Array(String)?
      if Noir::TreeSitter.node_type(node) == "element_value_array_initializer"
        names = binder_values(node, source, constants, owner, partial: true) || return
        return if names.empty? && Noir::TreeSitter.first_named_arg(node)
        names
      elsif name = resolve_annotation_string_value(node, source, constants, owner)
        [name]
      end
    end

    private def binder_parameter(method, source) : String?
      params = Noir::TreeSitter.field(method, "parameters") || return
      Noir::TreeSitter.each_named_child(params) do |param|
        declaration = parameter_declaration(param, source) || next
        name, type = declaration
        case simple_name(type)
        when "WebDataBinder", "ServletRequestDataBinder", "WebRequestDataBinder", "ExtendedServletRequestDataBinder", "DataBinder"
          return name
        end
      end
      nil
    end

    # Visit direct statements only. Calls in branches, lambdas and local
    # classes cannot establish unconditional restrictions on this binder.
    private def each_binder_call(method, source, receiver, &)
      body = Noir::TreeSitter.field(method, "body") || return
      Noir::TreeSitter.each_named_child(body) do |statement|
        next unless Noir::TreeSitter.node_type(statement) == "expression_statement"
        call = Noir::TreeSitter.first_named_arg(statement) || next
        case Noir::TreeSitter.node_type(call)
        when "assignment_expression"
          left = Noir::TreeSitter.field(call, "left")
          break if left && Noir::TreeSitter.node_text(left, source) == receiver
        when "method_invocation"
          object = Noir::TreeSitter.field(call, "object") || next
          next unless Noir::TreeSitter.node_text(Noir::TreeSitter.unwrap_expression(object), source) == receiver
          setter = Noir::TreeSitter.field(call, "name") || next
          args = Noir::TreeSitter.field(call, "arguments") || next
          yield Noir::TreeSitter.node_text(setter, source), args
        end
      end
    end

    private def binder_values(args, source, constants, owner, partial = false) : Array(String)?
      first = Noir::TreeSitter.first_named_arg(args).try { |arg| Noir::TreeSitter.unwrap_expression(arg) }
      if first
        case Noir::TreeSitter.node_type(first)
        when "null_literal"
          return [] of String
        when "array_creation_expression"
          if dimensions = Noir::TreeSitter.field(first, "dimensions")
            if size = Noir::TreeSitter.first_named_arg(dimensions)
              return [] of String if Noir::TreeSitter.node_text(size, source) == "0"
            end
          end
          args = Noir::TreeSitter.field(first, "value") || return
        end
      end
      values = [] of String
      Noir::TreeSitter.each_named_arg(args) do |arg|
        value = resolve_annotation_string_value(arg, source, constants, owner)
        return if !value && !partial
        values << value if value
      end
      values
    end

    # Separate literal paths from wildcards once per setter.
    class FieldPatterns
      @exact : Array(String)
      @wildcards : Array(String)

      def initialize(patterns : Array(String))
        @wildcards, @exact = patterns.partition(&.includes?('*'))
      end

      def empty? : Bool
        @exact.empty? && @wildcards.empty?
      end

      def matches?(name : String) : Bool
        @exact.includes?(name) || @wildcards.any? { |pattern| field_match?(pattern, name) }
      end

      # Only '*' is special. Retry from the last star with one more byte.
      private def field_match?(pattern : String, name : String) : Bool
        p = i = retry_at = 0
        star = -1
        while i < name.bytesize
          if p < pattern.bytesize && pattern.byte_at(p) == '*'.ord
            star = p
            p += 1
            retry_at = i
          elsif p < pattern.bytesize && pattern.byte_at(p) == name.byte_at(i)
            p += 1
            i += 1
          elsif star >= 0
            p = star + 1
            retry_at += 1
            i = retry_at
          else
            return false
          end
        end
        while p < pattern.bytesize && pattern.byte_at(p) == '*'.ord
          p += 1
        end
        p == pattern.bytesize
      end
    end
  end
end
