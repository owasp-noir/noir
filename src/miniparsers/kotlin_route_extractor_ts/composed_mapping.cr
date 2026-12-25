# Part of Noir::TreeSitterKotlinRouteExtractor: composed mapping annotations
# whose path or method comes from the use site through `@get:AliasFor`.
module Noir
  module TreeSitterKotlinRouteExtractor
    # Attributes of `@RequestMapping` and its verb shortcuts that set no path
    # or method.
    COMPOSED_INERT_ATTRIBUTES = {"name", "params", "headers", "consumes", "produces"}
    COMPOSED_METHOD_VERBS     = {"GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS", "TRACE"}
    COMPOSED_METHOD_RE        = /\A(?:(?:[A-Za-z_][A-Za-z0-9_]*\.)*RequestMethod\.)?([A-Z]+)\z/
    # Any annotation declaration, Kotlin `annotation class X` or Java
    # `@interface X`, mapping or not.
    ANNOTATION_DECLARATION_RE = /(?:\bannotation\s+(?:(?:public|internal|private|protected|expect|actual)\s+)*class|@interface)\s+`?([A-Za-z_][A-Za-z0-9_]*)/

    alias MetaCandidates = Hash(String, Array(Tuple(String, MetaMapping?)))
    COMPOSED_PACKAGE_RE = /^[ \t]*package[ \t]+([\w.]+)/m
    COMPOSED_IMPORT_RE  = /^[ \t]*import[ \t]+([\w.]+?)(\.\*)?(?:[ \t]+as[ \t]+(\w+))?[ \t]*;?[ \t]*$/m

    # The simple names of the annotation types `source` declares and the
    # package it declares them in. Over-reading (a declaration in a comment)
    # only makes a name ambiguous, never resolved.
    def annotation_declarations(source : String) : Tuple(String, Array(String))
      code = Noir::KotlinSourceMask.visible(source)
      names = [] of String
      code.scan(ANNOTATION_DECLARATION_RE) { |match| names << match[1] }
      {code.match(COMPOSED_PACKAGE_RE).try(&.[1]) || "", names}
    end

    # The composed mappings one file sees. `candidates` holds the names
    # several annotation types share, each with its package and the mapping
    # it composes (nil for one that maps none). A use resolves the way Kotlin
    # does: an explicit import, then the file's own package, then a star
    # import. A use that resolves to no single mapping applies none.
    def meta_mappings_for_source(source : String, mappings : MetaMappings, candidates : MetaCandidates) : MetaMappings
      code = Noir::KotlinSourceMask.visible(source)
      used = candidates.keys.select { |name| code.includes?("@#{name}") || code.includes?(".#{name}") }
      return mappings if used.empty?
      view = mappings.dup
      package = code.match(COMPOSED_PACKAGE_RE).try(&.[1]) || ""
      used.each do |name|
        if mapping = resolve_meta_candidate(code, name, package, candidates[name])
          view[name] = mapping
        end
      end
      view
    end

    private def resolve_meta_candidate(source : String, name : String, package : String,
                                       candidates : Array(Tuple(String, MetaMapping?))) : MetaMapping?
      # A qualified use is not resolved through imports here.
      return if source.matches?(/@[\w.]+\.#{name}\b/)
      stars = [] of String
      source.scan(COMPOSED_IMPORT_RE) do |match|
        if match[2]?
          stars << match[1]
          next
        end
        owner, _, imported = match[1].rpartition('.')
        next unless (match[3]? || imported) == name
        return if imported != name
        # A nested type is imported through its outer class.
        return single_meta_mapping(candidates.select { |pkg, _| owner == pkg || owner.starts_with?("#{pkg}.") })
      end
      local = candidates.select { |pkg, _| pkg == package }
      return single_meta_mapping(local) unless local.empty?
      single_meta_mapping(candidates.select { |pkg, _| stars.includes?(pkg) })
    end

    private def single_meta_mapping(matches : Array(Tuple(String, MetaMapping?))) : MetaMapping?
      return if matches.empty?
      mapping = matches.first[1]
      matches.all? { |entry| entry[1] == mapping } ? mapping : nil
    end

    # What a composed mapping annotation maps on a class: its paths, and
    # whether, mapping none, it passes an argument that could not be read.
    private record ComposedPrefix, paths : Array(String), unread : Bool, unread_paths : Set(String)

    # Nil when `name` is not a composed mapping.
    private def composed_class_paths(name : String, args : LibTreeSitter::TSNode?, source : String,
                                     string_constants : Hash(String, String),
                                     local_string_constants : Hash(String, String),
                                     meta_mappings : MetaMappings?) : ComposedPrefix?
      return unless meta = meta_mappings.try &.[name]?
      if use = resolve_meta_use(meta, args, source, string_constants, local_string_constants)
        return ComposedPrefix.new(meta.paths, true, meta.paths.to_set) if use.unresolved
        return ComposedPrefix.new(use.paths, false, use.unread)
      end
      unread = meta.paths.empty? && unread_mapping_argument?(args, source, string_constants, local_string_constants)
      ComposedPrefix.new(meta.paths, unread, Set(String).new)
    end

    # Annotations the grammar left outside the class (stray, infix or split
    # shapes): a direct mapping read from them wins as before, so a composed
    # one only applies when none maps a path. `found` collects them.
    private def stray_composed_paths(name : String, args : LibTreeSitter::TSNode?, source : String,
                                     string_constants : Hash(String, String),
                                     local_string_constants : Hash(String, String),
                                     meta_mappings : MetaMappings?,
                                     found : Array(ComposedPrefix)) : Bool
      return false unless composed = composed_class_paths(name, args, source, string_constants, local_string_constants, meta_mappings)
      found << composed
      true
    end

    private def composed_prefixes(found : Array(ComposedPrefix), unresolved : Bool, unread_paths : Set(String)) : MappingPrefixes
      if entry = found.find { |composed| !composed.paths.empty? }
        return MappingPrefixes.new(entry.paths.uniq, unread_paths: unread_paths | entry.unread_paths)
      end
      MappingPrefixes.new([""], unresolved || found.any?(&.unread))
    end

    # The primary-constructor parameters of an `annotation class` meta-annotated
    # with `mapping`, in declaration order.
    private def meta_params(decl : LibTreeSitter::TSNode, source : String, mapping : String) : Array(MetaParam)
      params = [] of MetaParam
      Noir::TreeSitter.each_named_child(decl) do |ctor|
        next unless Noir::TreeSitter.node_type(ctor) == "primary_constructor"
        Noir::TreeSitter.each_named_child(ctor) do |param|
          next unless Noir::TreeSitter.node_type(param) == "class_parameter"
          parts = [] of LibTreeSitter::TSNode
          vararg = false
          Noir::TreeSitter.each_named_child(param) do |part|
            case Noir::TreeSitter.node_type(part)
            when "modifiers"            then vararg ||= Noir::TreeSitter.node_text(part, source).matches?(/\bvararg\b/)
            when "binding_pattern_kind" then next
            else                             parts << part
            end
          end
          name_node = parts.first?
          return [] of MetaParam unless name_node && Noir::TreeSitter.node_type(name_node) == "simple_identifier"
          name = Noir::TreeSitter.node_text(name_node, source)
          default = parts[2]?.try { |node| Noir::TreeSitter.node_text(node, source).gsub(/\s+/, "") }
          empty_default = default.nil? || default.in?("[]", "arrayOf()", "emptyArray()", "\"\"")
          params << MetaParam.new(name, meta_param_target(param, source, name, mapping), empty_default, vararg)
        end
      end
      params
    end

    # Which mapping attribute the parameter's `@get:AliasFor` names.
    private def meta_param_target(param : LibTreeSitter::TSNode, source : String, name : String, mapping : String) : Symbol
      if mods = find_modifiers(param)
        Noir::TreeSitter.each_named_child(mods) do |ann|
          next unless Noir::TreeSitter.node_type(ann) == "annotation"
          entry = annotation_name_and_args(ann, source)
          next unless entry && simple_annotation_name(entry[0]) == "AliasFor"
          return :unknown unless getter_use_site?(ann, source)
          return alias_target(entry[1], source, name, mapping)
        end
      end
      # Older Spring overrides a same-named attribute by convention.
      name.in?("path", "method") ? :unknown : :none
    end

    private def getter_use_site?(ann : LibTreeSitter::TSNode, source : String) : Bool
      Noir::TreeSitter.each_named_child(ann) do |child|
        next unless Noir::TreeSitter.node_type(child) == "use_site_target"
        return Noir::TreeSitter.node_text(child, source).delete("@: \t") == "get"
      end
      false
    end

    private def alias_target(args : LibTreeSitter::TSNode?, source : String, name : String, mapping : String) : Symbol
      alias_annotation = nil
      attribute = name
      if args
        Noir::TreeSitter.each_named_child(args) do |arg|
          next unless Noir::TreeSitter.node_type(arg) == "value_argument"
          kind, key, node = classify_value_argument(arg, source)
          return :unknown unless node
          if kind == :keyword && key == "annotation"
            alias_annotation = Noir::TreeSitter.node_text(node, source)
          elsif kind == :positional || (kind == :keyword && key.in?("attribute", "value"))
            return :unknown if Noir::TreeSitter.node_type(node) != "string_literal" || Noir::TreeSitter.node_text(node, source).includes?('$')
            attribute = decode_string_literal(node, source)
          else
            return :unknown
          end
        end
      end
      # Without `annotation =` the alias pairs attributes of the composed
      # annotation itself, which may in turn reach the mapping.
      return :unknown unless alias_annotation && simple_annotation_name(alias_annotation.rchop("::class")) == mapping
      case attribute
      when "path", "value"                 then :path
      when "method"                        then mapping == "RequestMapping" ? :method : :unknown
      when .in?(COMPOSED_INERT_ATTRIBUTES) then :none
      else                                      :unknown
      end
    end

    # The paths and methods one use of a composed annotation maps, read
    # through the parameters aliased to the mapping.
    private record MetaUse, paths : Array(String), methods : Array(String), unread : Set(String), unresolved : Bool = false

    # Nil when the use passes no aliased parameter: the declaration's own
    # values apply. A use passing one whose value cannot be read for certain
    # is `unresolved`, so its routes are flagged rather than silently wrong.
    private def resolve_meta_use(meta : MetaMapping,
                                 args : LibTreeSitter::TSNode?,
                                 source : String,
                                 string_constants : Hash(String, String),
                                 local_string_constants : Hash(String, String)) : MetaUse?
      return if args.nil? || meta.params.all? { |param| param.target == :none }
      unresolved = MetaUse.new(meta.paths, meta.methods, Set(String).new, true)
      return unresolved unless entries = composed_use_arguments(args, source)
      # Every positional argument from a `vararg` parameter on binds to it.
      bound = Hash(String, Array(Tuple(Symbol, LibTreeSitter::TSNode))).new
      position = 0
      named = false
      entries.each do |kind, key, node|
        return unresolved unless node
        if kind == :keyword
          named = true
          param = meta.params.find { |entry| entry.name == key }
          return unresolved if param.nil? || bound.has_key?(param.name)
        else
          return unresolved if named
          param = meta.params[position]?
          return unresolved unless param
          position += 1 unless param.vararg
        end
        (bound[param.name] ||= [] of Tuple(Symbol, LibTreeSitter::TSNode)) << {kind, node}
      end

      paths = nil
      methods = nil
      unread = Set(String).new
      meta.params.each do |param|
        values = bound[param.name]?
        case param.target
        when :path
          next unless values
          paths = [] of String
          values.each do |kind, node|
            return unresolved unless read = composed_path_values(node, kind, source, string_constants, local_string_constants, unread)
            paths.concat(read)
          end
        when :method
          next unless values
          methods = [] of String
          values.each do |_, node|
            return unresolved unless read = composed_method_values(node, source)
            methods.concat(read)
          end
        when :unknown
          return unresolved if values
        end
      end
      return unless paths || methods

      # An aliased parameter left out takes its own default, not the
      # declaration's mapping value; only an empty one on both sides is known.
      meta.params.each do |param|
        next if bound.has_key?(param.name)
        case param.target
        when :path    then return unresolved unless param.empty_default && meta.paths.empty?
        when :method  then return unresolved unless param.empty_default && meta.methods.empty?
        when :unknown then return unresolved unless param.empty_default
        end
      end
      MetaUse.new(paths || meta.paths, methods || meta.methods, unread)
    end

    # The use-site arguments as `classify_value_argument` reads them. A class
    # annotation the grammar leaves outside its class keeps them in a
    # `parenthesized_expression`, which holds one positional argument.
    private def composed_use_arguments(args : LibTreeSitter::TSNode, source : String) : Array(Tuple(Symbol, String, LibTreeSitter::TSNode?))?
      entries = [] of Tuple(Symbol, String, LibTreeSitter::TSNode?)
      case Noir::TreeSitter.node_type(args)
      when "value_arguments"
        Noir::TreeSitter.each_named_child(args) do |arg|
          entries << classify_value_argument(arg, source) if Noir::TreeSitter.node_type(arg) == "value_argument"
        end
      when "parenthesized_expression"
        return if Noir::TreeSitter.node_has_error?(args) || LibTreeSitter.ts_node_named_child_count(args) != 1
        return unless inner = Noir::TreeSitter.first_named_child(args)
        return unless Noir::TreeSitter.node_type(inner).in?("collection_literal", "string_literal", "navigation_expression", "call_expression")
        entries << {:positional, "", inner}
      else
        return
      end
      entries
    end

    private def composed_path_values(node : LibTreeSitter::TSNode, kind : Symbol, source : String,
                                     string_constants : Hash(String, String),
                                     local_string_constants : Hash(String, String),
                                     unread : Set(String)) : Array(String)?
      if kind == :bare_identifier
        value = local_string_constants[Noir::TreeSitter.node_text(node, source)]?
        return value ? [KotlinStringLiteral.render(value)].reject(&.empty?) : nil
      end
      elements = composed_array_elements(node, source)
      return unless elements
      values = [] of String
      elements.each do |element|
        return if Noir::TreeSitter.node_type(element).in?("collection_literal", "call_expression", "spread_expression")
        return unless resolve_string_value(element, source, string_constants, local_string_constants)
        collect_string_values(element, source, values, string_constants, local_string_constants, unread_paths: unread)
      end
      values
    end

    private def composed_method_values(node : LibTreeSitter::TSNode, source : String) : Array(String)?
      elements = composed_array_elements(node, source)
      return if elements.nil? || elements.empty?
      elements.map do |element|
        return unless Noir::TreeSitter.node_type(element).in?("navigation_expression", "simple_identifier")
        verb = Noir::TreeSitter.node_text(element, source).gsub(/\s+/, "").match(COMPOSED_METHOD_RE).try(&.[1])
        return unless verb && COMPOSED_METHOD_VERBS.includes?(verb)
        verb
      end
    end

    # The elements of `[a, b]` or `arrayOf(a, b)`, else the single value.
    private def composed_array_elements(node : LibTreeSitter::TSNode, source : String) : Array(LibTreeSitter::TSNode)?
      elements = [] of LibTreeSitter::TSNode
      case Noir::TreeSitter.node_type(node)
      when "collection_literal"
        Noir::TreeSitter.each_named_child(node) { |element| elements << element }
      when "call_expression"
        callee = Noir::TreeSitter.first_named_child(node)
        return unless callee && Noir::TreeSitter.node_text(callee, source) == "arrayOf"
        Noir::TreeSitter.each_named_child(node) do |suffix|
          next if suffix == callee
          return unless Noir::TreeSitter.node_type(suffix) == "call_suffix"
          Noir::TreeSitter.each_named_child(suffix) do |list|
            return unless Noir::TreeSitter.node_type(list) == "value_arguments"
            Noir::TreeSitter.each_named_child(list) do |arg|
              next unless Noir::TreeSitter.node_type(arg) == "value_argument"
              kind, _, value = classify_value_argument(arg, source)
              return unless value && kind != :keyword
              elements << value
            end
          end
        end
      else
        elements << node
      end
      elements
    end
  end
end
