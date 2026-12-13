require "../ext/tree_sitter/tree_sitter"
require "../models/endpoint"
require "./jvm_ts_helpers"

module Noir
  # Spring `PathMatchConfigurer.addPathPrefix(prefix, predicate)` rules from `configurePathMatch` bodies, and the
  # type facts that decide which handler class each prefixes: the first rule whose predicate accepts the class wins.
  # `HandlerTypePredicate` selectors and one-test name lambdas are read; any other predicate is `Opaque`, and a
  # class that reaches one gets no prefix and is unresolved.
  module SpringPathPrefix
    extend self
    extend JvmTsHelpers::JavaCalls
    extend JvmTsHelpers::Modifiers

    enum Kind
      ClassName
      Packages
      PackageClasses
      Annotations
      Assignable
      AnyType
      Opaque
    end

    # Imports and package of one file, to resolve the type names written in it.
    record FileScope, package : String, imports : Hash(String, String), wildcards : Array(String), local : Hash(String, String)
    record Selector, kind : Kind, values : Array(String) = [] of String
    # `prefix` is nil when its expression could not be read; `registered` when Spring is known to create the configurer.
    record Rule, prefix : String?, selectors : Array(Selector), source_id : String, conditional : Bool, scope : FileScope, registered : Bool
    record TypeDecl, package : String, annotations : Array(String), supertypes : Array(String), scope : FileScope

    PREDICATE_FACTORIES = {"forBasePackage" => Kind::Packages, "forBasePackageClass" => Kind::PackageClasses,
                           "forAnnotation" => Kind::Annotations, "forAssignableType" => Kind::Assignable}
    BUILDER_METHODS = {"basePackage" => Kind::Packages, "basePackageClass" => Kind::PackageClasses,
                       "annotation" => Kind::Annotations, "assignableType" => Kind::Assignable}
    DECLARATIONS = {"class_declaration", "interface_declaration", "enum_declaration", "record_declaration", "annotation_type_declaration"}
    UNRESOLVED   = {"", Endpoint::RESOLUTION_UNRESOLVED}
    WEB_BIND     = "org.springframework.web.bind.annotation"
    STEREOTYPE   = "org.springframework.stereotype"
    CONTEXT      = "org.springframework.context.annotation"
    # Spring annotations a class commonly carries, by package, with their meta-annotations: a wildcard import of
    # the package supplies the name, and a class carrying one reaches exactly these.
    LIBRARY_ANNOTATIONS = {
      WEB_BIND => {"RestController" => ["#{STEREOTYPE}.Controller", "#{WEB_BIND}.ResponseBody"], "ResponseBody" => [] of String,
                   "RestControllerAdvice" => ["#{WEB_BIND}.ControllerAdvice", "#{WEB_BIND}.ResponseBody"], "Mapping" => [] of String,
                   "ControllerAdvice" => ["#{STEREOTYPE}.Component"], "RequestMapping" => ["#{WEB_BIND}.Mapping", "org.springframework.aot.hint.annotation.Reflective"]},
      STEREOTYPE => {"Controller" => ["#{STEREOTYPE}.Component"], "Service" => ["#{STEREOTYPE}.Component"], "Repository" => ["#{STEREOTYPE}.Component"],
                     "Component" => ["#{STEREOTYPE}.Indexed"], "Indexed" => [] of String},
      CONTEXT => {"Configuration" => ["#{STEREOTYPE}.Component"], "Profile" => ["#{CONTEXT}.Conditional"], "Conditional" => [] of String},
    }
    STEREOTYPES = {"Configuration", "AutoConfiguration", "SpringBootApplication", "SpringBootConfiguration", "Component", "Service", "Repository", "Controller", "RestController", "ControllerAdvice", "RestControllerAdvice"}

    # Declared types of the scanned sources, by fully qualified name.
    class TypeIndex
      # nil value: the name is declared more than once.
      getter types = Hash(String, TypeDecl?).new
      @by_file = Hash(Tuple(String, String), String?).new

      def add(path : String, root : LibTreeSitter::TSNode, source : String) : Nil
        scope = SpringPathPrefix.file_scope(root, source)
        SpringPathPrefix.each_type(root, source, scope.package) do |fqn, decl|
          types[fqn] = types.has_key?(fqn) ? nil : TypeDecl.new(scope.package, SpringPathPrefix.annotation_names(decl, source), SpringPathPrefix.supertype_names(decl, source), scope)
          key = {path, fqn.split('.').last}
          @by_file[key] = @by_file.has_key?(key) ? nil : fqn
        end
      end

      def fqn_for(path : String, simple_name : String) : String?
        @by_file[{path, simple_name}]?
      end

      def project?(fqn : String) : Bool
        types.has_key?(fqn)
      end

      # The fully qualified name `name` refers to in `scope`; a type outside
      # the scan gets a name no project type has; nil when it cannot be told.
      def resolve(name : String, scope : FileScope) : String?
        name = name.gsub(/<.*>|@\w+\s*/, "").strip
        if name.includes?('.')
          return name if project?(name)
          head, _, rest = name.partition('.')
          outer = resolve(head, scope)
          return outer && project?(outer) ? "#{outer}.#{rest}" : name
        end
        return scope.imports[name] if scope.imports.has_key?(name)
        return scope.local[name] if scope.local.has_key?(name)
        return "#{scope.package}.#{name}" if project?("#{scope.package}.#{name}")
        found = scope.wildcards.map { |pkg| "#{pkg}.#{name}" }.select { |fqn| project?(fqn) }
        return found.size > 1 ? nil : found.first unless found.empty?
        # A Spring package known to declare the name: another on-demand import supplying it would not compile.
        library = scope.wildcards.select { |pkg| LIBRARY_ANNOTATIONS[pkg]?.try(&.has_key?(name)) }
        library.size == 1 ? "#{library.first}.#{name}" : "?.#{name}"
      end
    end

    # Prefix for handler class `fqn` (nil: not identified) and how it was read: nil when certain, `heuristic` from a
    # conditional configurer, or `unresolved` with no prefix, as from a configurer not known to be a bean.
    def prefix_for(rules : Array(Rule), fqn : String?, index : TypeIndex) : Tuple(String, String?)
      return {"", nil} if rules.empty?
      return UNRESOLVED unless fqn && (decl = index.types[fqn]?)

      shared = rules.group_by(&.prefix).select { |_, group| group.map(&.source_id).uniq!.size > 1 }.keys
      found = nil.as(Rule?)
      # Rules of one configurer are ordered (a repeated prefix keeps its place and takes the new predicate);
      # the order between configurers is not, so two configurers that both match leave it unresolved.
      rules.group_by(&.source_id).each_value do |group|
        ordered = [] of Rule
        group.each do |rule|
          return UNRESOLVED unless rule.prefix
          at = ordered.index { |seen| seen.prefix == rule.prefix }
          at ? (ordered[at] = rule) : (ordered << rule)
        end
        ordered.each do |rule|
          next if (matched = matches?(rule, fqn, decl, index)) == false
          return UNRESOLVED if matched.nil? || found || shared.includes?(rule.prefix) || !rule.registered
          found = rule
          break
        end
      end
      return {"", nil} unless found
      {found.prefix.to_s, found.conditional ? Endpoint::RESOLUTION_HEURISTIC : nil}
    end

    # Selectors are alternatives; nil when the answer is not known.
    private def matches?(rule : Rule, fqn : String, decl : TypeDecl, index : TypeIndex) : Bool?
      results = rule.selectors.flat_map do |selector|
        case selector.kind
        when .any_type?   then [true]
        when .opaque?     then [nil]
        when .packages?   then [selector.values.any? { |base| in_package?(decl.package, base) }]
        when .class_name? then [name_test(selector.values, fqn, decl.package)]
        else
          selector.values.map do |name|
            next unless target = index.resolve(name, rule.scope)
            case selector.kind
            when .annotations? then annotated?(fqn, target, index)
            when .assignable?  then assignable?(fqn, target, index)
            else                    index.types[target]?.try { |anchor| in_package?(decl.package, anchor.package) }
            end
          end
        end
      end
      results.includes?(true) || (results.includes?(nil) ? nil : false)
    end

    private def name_test(values : Array(String), fqn : String, package : String) : Bool
      accessor, test, literal = values
      nested = fqn.lchop("#{package}.")
      value = case accessor
              when "getSimpleName" then nested.split('.').last
              when "getName"       then [package, nested.tr(".", "$")].reject(&.empty?).join('.')
              else                      package
              end
      case test
      when "startsWith" then value.starts_with?(literal)
      when "endsWith"   then value.ends_with?(literal)
      when "equals"     then value == literal
      else                   value.includes?(literal)
      end
    end

    # `forBasePackage` compares the class name with the package plus a dot.
    private def in_package?(package : String, base : String) : Bool
      "#{package}.".starts_with?(base.ends_with?('.') ? base : "#{base}.")
    end

    # `fqn` and its supertypes, the transitive ones inside the scan; nil when one could not be identified.
    private def hierarchy(fqn : String, index : TypeIndex) : Array(String)?
      seen = [fqn]
      seen.each do |name|
        next unless index.project?(name)
        return unless decl = index.types[name]
        decl.supertypes.each do |super_name|
          return unless resolved = index.resolve(super_name, decl.scope)
          seen << resolved unless seen.includes?(resolved)
        end
      end
      seen
    end

    # `ClassUtils.isAssignable`. A type outside the scan cannot extend one inside it; any other target is only decided when found.
    private def assignable?(fqn : String, target : String, index : TypeIndex) : Bool?
      return unless types = hierarchy(fqn, index)
      types.includes?(target) || (index.project?(target) ? false : nil)
    end

    # `AnnotationUtils.findAnnotation`: on the class, its supertypes and through meta-annotations. Outside the scan
    # only the known Spring annotations carry meta-annotations; nil when a name, or a project type, cannot be read.
    private def annotated?(fqn : String, target : String, index : TypeIndex) : Bool?
      return unless types = hierarchy(fqn, index)
      known = true
      # A type outside the scan cannot carry a project annotation, so only a library target needs its name.
      library = !index.project?(target)
      types.each do |name|
        if index.project?(name)
          next known = false unless decl = index.types[name]
          known = false if decl.supertypes.any? { |super_name| unread?(index.resolve(super_name, decl.scope), decl.scope, library) }
          reached = decl.annotations.compact_map do |written|
            resolved = index.resolve(written, decl.scope)
            unread?(resolved, decl.scope, library) ? (known = false; nil) : resolved
          end
        else
          reached = LIBRARY_ANNOTATIONS[name.rpartition('.').first]?.try(&.[name.rpartition('.').last]?) || [] of String
        end
        return true if reached.includes?(target)
        reached.each { |resolved| types << resolved unless types.includes?(resolved) }
      end
      known ? false : nil
    end

    # A name not resolved, or one an on-demand import may supply.
    private def unread?(resolved : String?, scope : FileScope, library : Bool) : Bool
      resolved.nil? || (library && resolved.starts_with?("?.") && !scope.wildcards.empty?)
    end

    def file_scope(root : LibTreeSitter::TSNode, source : String) : FileScope
      package = ""
      imports = Hash(String, String).new
      wildcards = [] of String
      Noir::TreeSitter.each_named_child(root) do |node|
        ty = Noir::TreeSitter.node_type(node)
        next unless ty.in?("package_declaration", "import_declaration")
        name = ""
        Noir::TreeSitter.each_named_child(node) { |child| name = Noir::TreeSitter.node_text(child, source) if Noir::TreeSitter.node_type(child).in?("scoped_identifier", "identifier") }
        if ty == "package_declaration"
          package = name
        elsif Noir::TreeSitter.node_text(node, source).rstrip(" ;").ends_with?('*')
          wildcards << name
        else
          imports[name.split('.').last] = name
        end
      end
      local = Hash(String, String).new
      each_type(root, source, package) { |fqn, _| local[fqn.split('.').last] ||= fqn }
      FileScope.new(package, imports, wildcards, local)
    end

    def each_type(node : LibTreeSitter::TSNode, source : String, outer : String, &block : String, LibTreeSitter::TSNode ->) : Nil
      Noir::TreeSitter.each_named_child(node) do |child|
        next unless DECLARATIONS.includes?(Noir::TreeSitter.node_type(child)) && (name = Noir::TreeSitter.field(child, "name"))
        fqn = [outer, Noir::TreeSitter.node_text(name, source)].reject(&.empty?).join('.')
        block.call(fqn, child)
        Noir::TreeSitter.field(child, "body").try { |body| each_type(body, source, fqn, &block) }
      end
    end

    def annotation_names(decl : LibTreeSitter::TSNode, source : String) : Array(String)
      names = [] of String
      find_modifiers(decl).try do |mods|
        Noir::TreeSitter.each_named_child(mods) do |child|
          next unless Noir::TreeSitter.node_type(child).in?("annotation", "marker_annotation")
          Noir::TreeSitter.field(child, "name").try { |name| names << Noir::TreeSitter.node_text(name, source) }
        end
      end
      names
    end

    def supertype_names(decl : LibTreeSitter::TSNode, source : String) : Array(String)
      names = [] of String
      Noir::TreeSitter.each_named_child(decl) do |child|
        next unless Noir::TreeSitter.node_type(child).in?("superclass", "super_interfaces", "extends_interfaces")
        Noir::TreeSitter.walk(child) do |type_node|
          next unless Noir::TreeSitter.parent(type_node).try { |parent| Noir::TreeSitter.node_type(parent).in?("superclass", "type_list") }
          names << Noir::TreeSitter.node_text(type_node, source)
        end
      end
      names
    end

    # Rules from every `configurePathMatch(PathMatchConfigurer)` body in the file, each body its own source.
    # `@Profile` / `@Conditional*` on an enclosing class or method makes them conditional.
    def extract_rules(node : LibTreeSitter::TSNode, source : String, constants : Hash(String, String), path : String,
                      scope : FileScope = file_scope(node, source), conditional = false, rules = [] of Rule) : Array(Rule)
      ty = Noir::TreeSitter.node_type(node)
      if ty.in?("class_declaration", "method_declaration")
        conditional ||= annotation_names(node, source).any?(&.split('.').last.matches?(/\A(?:Profile|Conditional\w*)\z/))
      end
      if ty == "method_declaration" && (param = configurer_param(node, source))
        read_configurer(node, param, source, constants, "#{path}:#{LibTreeSitter.ts_node_start_byte(node)}", scope, conditional, registered?(node, source), rules)
      else
        Noir::TreeSitter.each_named_child(node) { |child| extract_rules(child, source, constants, path, scope, conditional, rules) }
      end
      rules
    end

    # The parameter name of a `configurePathMatch(PathMatchConfigurer c)`.
    private def configurer_param(method : LibTreeSitter::TSNode, source : String) : String?
      return unless (name = Noir::TreeSitter.field(method, "name")) && (params = Noir::TreeSitter.field(method, "parameters"))
      return unless Noir::TreeSitter.node_text(name, source).in?("configurePathMatch", "configurePathMatching")
      return unless Noir::TreeSitter.named_arg_count(params) == 1 && (param = Noir::TreeSitter.first_named_arg(params))
      return unless (type = Noir::TreeSitter.field(param, "type")) && Noir::TreeSitter.node_text(type, source).split('.').last == "PathMatchConfigurer"
      Noir::TreeSitter.field(param, "name").try { |param_name| Noir::TreeSitter.node_text(param_name, source) }
    end

    # Spring creates the configurer: its class carries a stereotype, or it is anonymous and made in a `@Bean` method of one.
    private def registered?(method, source) : Bool
      holder = Noir::TreeSitter.parent(method).try { |body| Noir::TreeSitter.parent(body) }
      if holder && Noir::TreeSitter.node_type(holder) == "object_creation_expression"
        while (holder = Noir::TreeSitter.parent(holder)) && !Noir::TreeSitter.node_type(holder).in?("method_declaration", "class_body")
        end
        return false unless holder && annotation_names(holder, source).any? { |name| name.split('.').last == "Bean" }
        holder = Noir::TreeSitter.parent(holder).try { |body| Noir::TreeSitter.parent(body) }
      end
      !!holder && DECLARATIONS.includes?(Noir::TreeSitter.node_type(holder)) && annotation_names(holder, source).any? { |name| STEREOTYPES.includes?(name.split('.').last) }
    end

    # Only `param.addPathPrefix(...)` chains that are whole statements of the body are read; a call anywhere
    # else, or the configurer handed on, makes the configurer opaque.
    private def read_configurer(method, param, source, constants, source_id, scope, conditional, registered, rules) : Nil
      return unless body = Noir::TreeSitter.field(method, "body")
      read = [] of Rule
      Noir::TreeSitter.each_named_child(body) do |statement|
        next unless Noir::TreeSitter.node_type(statement) == "expression_statement" && (call = Noir::TreeSitter.first_named_child(statement))
        links = [] of LibTreeSitter::TSNode
        while Noir::TreeSitter.node_type(call) == "method_invocation" && (object = Noir::TreeSitter.field(call, "object"))
          links.unshift(call)
          call = object
        end
        next unless Noir::TreeSitter.node_type(call) == "identifier" && Noir::TreeSitter.node_text(call, source) == param
        links.each { |link| read << read_rule(link, source, constants, source_id, scope, conditional, registered) if method_invocation_method_name(link, source) == "addPathPrefix" }
      end
      calls = 0
      handed_on = false
      Noir::TreeSitter.walk(body) do |child|
        if Noir::TreeSitter.node_type(child) == "method_invocation"
          calls += 1 if method_invocation_method_name(child, source) == "addPathPrefix"
        elsif Noir::TreeSitter.node_type(child) == "identifier" && Noir::TreeSitter.node_text(child, source) == param
          object = Noir::TreeSitter.parent(child).try { |parent| Noir::TreeSitter.field(parent, "object") }
          handed_on ||= !object || LibTreeSitter.ts_node_start_byte(object) != LibTreeSitter.ts_node_start_byte(child) || Noir::TreeSitter.node_type(object) != "identifier"
        end
      end
      read = [Rule.new(nil, [Selector.new(Kind::Opaque)], source_id, conditional, scope, registered)] if handed_on || calls != read.size
      rules.concat(read)
    end

    private def read_rule(call, source, constants, source_id, scope, conditional, registered) : Rule
      args = [] of LibTreeSitter::TSNode
      argument_list_node(call).try { |list| Noir::TreeSitter.each_named_arg(list) { |arg| args << arg } }
      prefix, selectors = args.size == 2 ? {resolve_string_value(args[0], source, constants), predicate_selectors(args[1], source, constants)} : {nil, nil}
      Rule.new(prefix, selectors || [Selector.new(Kind::Opaque)], source_id, conditional, scope, registered)
    end

    # `HandlerTypePredicate.forX(...)`, `forAnyHandlerType()`, `builder()...build()` or a name lambda; else nil.
    private def predicate_selectors(node, source, constants) : Array(Selector)?
      return name_selector(node, source, constants).try { |selector| [selector] } if Noir::TreeSitter.node_type(node) == "lambda_expression"
      return unless Noir::TreeSitter.node_type(node) == "method_invocation" && (object = Noir::TreeSitter.field(node, "object"))
      name = method_invocation_method_name(node, source)
      if handler_type_predicate?(object, source)
        return [Selector.new(Kind::AnyType)] if name == "forAnyHandlerType"
        return unless (kind = PREDICATE_FACTORIES[name]?) && (values = selector_values(node, kind, source, constants))
        return [values.empty? ? Selector.new(Kind::AnyType) : Selector.new(kind, values)]
      end
      return unless name == "build"
      selectors = [] of Selector
      while Noir::TreeSitter.node_type(object) == "method_invocation" && (receiver = Noir::TreeSitter.field(object, "object"))
        link_name = method_invocation_method_name(object, source)
        return selectors.empty? ? [Selector.new(Kind::AnyType)] : selectors if link_name == "builder" && handler_type_predicate?(receiver, source)
        return unless (kind = BUILDER_METHODS[link_name]?) && (values = selector_values(object, kind, source, constants))
        selectors << Selector.new(kind, values) unless values.empty?
        object = receiver
      end
    end

    # `cls -> cls.getSimpleName().startsWith("Api")`: one String test on a name of the class; nil for any other lambda.
    private def name_selector(lambda, source, constants) : Selector?
      return unless (params = Noir::TreeSitter.field(lambda, "parameters")) && (body = Noir::TreeSitter.field(lambda, "body"))
      return unless Noir::TreeSitter.node_type(body) == "method_invocation" && (accessor = Noir::TreeSitter.field(body, "object"))
      return unless Noir::TreeSitter.node_type(accessor) == "method_invocation" && (receiver = Noir::TreeSitter.field(accessor, "object"))
      return unless Noir::TreeSitter.node_type(receiver) == "identifier" && Noir::TreeSitter.node_text(receiver, source) == Noir::TreeSitter.node_text(params, source).delete("() ")
      return unless argument_list_node(accessor).try { |list| Noir::TreeSitter.named_arg_count(list) == 0 }
      return unless (list = argument_list_node(body)) && Noir::TreeSitter.named_arg_count(list) == 1 && (arg = Noir::TreeSitter.first_named_arg(list))
      name = method_invocation_method_name(accessor, source)
      test = method_invocation_method_name(body, source)
      return unless name.in?("getSimpleName", "getName", "getPackageName") && test.in?("startsWith", "endsWith", "equals", "contains")
      resolve_string_value(arg, source, constants).try { |literal| Selector.new(Kind::ClassName, [name, test, literal]) }
    end

    private def handler_type_predicate?(node : LibTreeSitter::TSNode, source : String) : Bool
      Noir::TreeSitter.node_text(node, source).in?("HandlerTypePredicate", "org.springframework.web.method.HandlerTypePredicate")
    end

    # Package literals (blank ones dropped, as Spring does) or class-literal type names; nil for anything else.
    private def selector_values(call, kind, source, constants) : Array(String)?
      values = [] of String
      argument_list_node(call).try do |list|
        Noir::TreeSitter.each_named_arg(list) do |arg|
          if kind.packages?
            return unless value = resolve_string_value(arg, source, constants)
            values << value.strip unless value.strip.empty?
          else
            return unless Noir::TreeSitter.node_type(arg) == "class_literal" && (type = Noir::TreeSitter.first_named_child(arg))
            values << Noir::TreeSitter.node_text(type, source)
          end
        end
      end
      values
    end
  end
end
