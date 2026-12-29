module Noir::TSContractExtractor
  # Only strings and unfinished routes escape the syntax tree. A request
  # that uses an imported schema holds its field list until the project
  # has filled it in, before any of the routes are finalized.
  class EffectFile
    # Reuse the names collected during the endpoint walk. A module
    # that forwards values still needs full export resolution on a miss.
    getter direct = Set(String).new
    property? forwards = false
    getter imports = {} of String => Tuple(String, String)
    getter namespaces = {} of String => String
    getter spreads = {} of String => Array(Array(String))
    getter mounts = {} of String => Set(String)
    getter pending = {} of String => Array(String)
    getter prefixes = {} of String => Set(String)
    getter roots = [] of Tuple(String?, Array(Route))

    def finish : Array(Route)
      result = [] of Route
      copies = MAX_RESOLVES
      @roots.each do |name, routes|
        if name && (prefixes = @prefixes[name]?)
          # Bound the product of group size and repeated mounts. The
          # first mount is always free, even for large generated APIs.
          if prefixes.size > 1
            prefixes.each_with_index do |prefix, i|
              break if i > 0 && routes.size > copies
              copies -= routes.size if i > 0
              routes.each do |route|
                if route.is_a?(EffectRoute)
                  result << route.mounted(prefix)
                else
                  result << Route.new(route.method, TSContractExtractor.effect_prefix(prefix, route.path), route.line)
                end
              end
            end
            next
          end
          routes.each { |route| route.path = TSContractExtractor.effect_prefix(prefixes.first, route.path) }
        end
        result.concat(routes)
      end
      result.each { |route| route.finish if route.is_a?(EffectRoute) }
      result
    end
  end

  def effect_file(source : String, path : String) : EffectFile
    file = EffectFile.new
    if source.includes?("HttpApiGroup") && EffectLiterals.new(source, file).read
      return file
    end
    # A partial literal read is never authoritative.
    file.roots.clear
    file.direct.clear
    extract(source, path, effect: true, file: file) { |node, ctx| effect_routes(node, ctx) }
    file
  end

  private def effect_mounts(file, ctx)
    return if (file.imports.empty? && file.namespaces.empty?) || !ctx.source.includes?("add") || !ctx.source.matches?(/\bHttpApi\b/)
    ctx.decls.each do |name, node|
      next unless effect_static_binding?(name, node, ctx)
      chain = effect_factory_chain(node, "HttpApi", ctx) || next
      # Walking outside-in means each add sees only prefixes after it.
      prefix = ""
      chain.each do |property, call|
        case property
        when "prefix"
          value = first_arg(call, ctx).try { |arg| string_value(arg, ctx) } || break
          break if value.bytesize + prefix.bytesize > MAX_EXPANDED_STRING_BYTES
          prefix = effect_prefix(prefix, value)
        when "add"
          each_arg(call, ctx) do |arg|
            local = effect_reference(arg, file, ctx) || next
            (file.mounts[local] ||= Set(String).new) << prefix
          end
        end
      end
    end
  end

  private def effect_group_name(name, exports, ctx)
    return unless name && exports && exports.includes?(name)
    node = ctx.decls[name]
    name if effect_static_binding?(name, node, ctx) && effect_factory_chain(node, "HttpApiGroup", ctx)
  end

  # A namespace member must refer to the imported binding. A computed
  # property or a member of an arbitrary value is not a module export.
  private def effect_reference(node, file, ctx)
    case ctx.grammar.type(node)
    when "identifier"
      name = text(node, ctx)
      name if file.imports.has_key?(name) && !ctx.decls.has_key?(name) && (!ctx.nested_effect? || !ctx.shadowed?(node, name))
    when "member_expression"
      object = TreeSitter.field(node, ctx.grammar.object_id) || return
      return unless ctx.grammar.type(object) == "identifier"
      local = text(object, ctx)
      from = file.namespaces[local]? || return
      return if ctx.decls.has_key?(local) || ctx.shadowed?(object, local)
      prop = TreeSitter.field(node, ctx.grammar.property_id) || return
      exported = text(prop, ctx)
      key = "#{local}.#{exported}"
      file.imports[key] = {from, exported}
      key
    end
  end

  # Only defer direct inputs. A projection may change the field list
  # before the provider has been read.
  private def effect_input_fields(node, ctx)
    file = ctx.effect_bindings.try(&.file)
    return schema_fields(node, ctx) unless file
    node = ctx.grammar.unwrap(node)
    if name = effect_reference(node, file, ctx)
      return file.pending[name] ||= [] of String
    end
    fields = schema_fields(node, ctx)
    if ctx.effect_bindings.try(&.field_spreads?)
      effect_factory_spreads(node, file, fields, ctx)
    end
    fields
  end

  private def effect_factory_spreads(node, file, fields, ctx)
    value = static_value(node, ctx) || return
    return unless effect_operation(value, "Schema", ctx) == "Struct"
    obj = first_arg(value, ctx) || return
    return unless ctx.grammar.type(obj) == "object"
    each_property(obj, ctx, keys_only: true) do |key, spread|
      next if key || ctx.grammar.type(spread) != "member_expression"
      prop = TreeSitter.field(spread, ctx.grammar.property_id) || next
      next unless text(prop, ctx) == "fields"
      call = TreeSitter.field(spread, ctx.grammar.object_id) || next
      next unless ctx.grammar.type(call) == "call_expression"
      fn = TreeSitter.field(call, ctx.grammar.function_id) || next
      local = effect_reference(fn, file, ctx) || next
      (file.spreads[local] ||= [] of Array(String)) << fields
    end
  end

  private def effect_static_binding?(name, node, ctx)
    ctx.constants.includes?(name) || ctx.grammar.type(node).in?("class_declaration", "abstract_class_declaration")
  end

  private def effect_factory_chain(node, owner, ctx)
    node = superclass_value(node) || node if ctx.grammar.type(node).in?("class_declaration", "abstract_class_declaration")
    chain = chain_links(ctx.grammar.unwrap(node), ctx)
    return if chain.empty? || chain.last[0] != "make"
    # An arbitrary transformation such as pipe(f) can change ownership.
    return unless chain.all? { |link, _| link.in?("make", "add", "addHttpApi", "prefix", "middleware", "addError", "annotate", "annotateMerge", "annotateContext") }
    head = receiver(chain.last[1], ctx) || return
    chain if effect_module?(head, owner, ctx)
  end

  # HttpRouter.prefixPath collapses a child root into the prefix. A
  # trailing slash on any other endpoint is part of its contract.
  def effect_prefix(prefix : String, path : String)
    return path if prefix.empty? || prefix == "/"
    path == "/" ? prefix.rchop('/') : URLPath.join(prefix, path)
  end
end
