module Noir::TSContractExtractor
  # Only strings and unfinished routes escape the syntax tree. A request
  # that uses an imported schema holds its field list until the project
  # has filled it in, before any of the routes are finalized.
  class EffectFile
    getter imports = {} of String => Tuple(String, String)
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

  class EffectProject
    getter requested = {} of String => Set(String)
    @targets = {} of String => Array(Tuple(String, Array(String)))

    def initialize(paths : Array(String), files : Hash(String, EffectFile))
      return unless files.any? { |_, file| !file.mounts.empty? || !file.pending.empty? }
      # Only resolve files selected for this scan. Never open an import.
      index = paths.to_h { |path| {File.expand_path(path), path} }
      files.each do |path, file|
        file.imports.each do |local, (from, name)|
          prefixes = file.mounts[local]?
          fields = file.pending[local]?
          next unless prefixes || fields
          next if from.includes?('\0')
          target = resolve(index, File.expand_path(from, File.dirname(path))) || next
          next if target == path
          if prefixes && (group = files[target]?)
            (group.prefixes[name] ||= Set(String).new).concat(prefixes)
          end
          if fields
            (@requested[target] ||= Set(String).new) << name
            (@targets[target] ||= [] of Tuple(String, Array(String))) << {name, fields}
          end
        end
      end
    end

    def register(path, schemas)
      @targets[path].each do |name, fields|
        schemas[name]?.try { |values| fields.concat(values) }
      end
    end

    # TypeScript sources commonly use the emitted JS extension. Ambiguous
    # siblings are safer left unlinked than assigned a different API's prefix.
    private def resolve(index, path)
      ext = File.extname(path)
      base = path.rchop(ext)
      extensions = case ext
                   when ".js"  then {".ts", ".tsx", ".js", ".jsx"}
                   when ".mjs" then {".mts", ".mjs"}
                   when ".cjs" then {".cts", ".cjs"}
                   when ".ts", ".tsx", ".mts", ".cts", ".jsx"
                     return index[path]?
                   else
                     # A dot can be part of the module name (items.group.ts).
                     base = path
                     {".ts", ".tsx", ".js", ".jsx", "/index.ts", "/index.tsx", "/index.js", "/index.jsx"}
                   end
      match = nil
      extensions.each do |suffix|
        key = suffix.starts_with?('/') ? File.join(base, suffix[1..]) : base + suffix
        next unless candidate = index[key]?
        return if match
        match = candidate
      end
      match
    end
  end

  def effect_file(source : String, path : String) : EffectFile
    file = EffectFile.new
    if source.includes?("HttpApiGroup") && EffectLiterals.new(source, file).read
      return file
    end
    file.roots.clear # A partial literal read is never authoritative.
    extract(source, path, effect: true, file: file) { |node, ctx| effect_routes(node, ctx) }
    file
  end

  private def effect_mounts(file, ctx)
    return if file.imports.empty? || !ctx.source.includes?("add")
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
            next unless ctx.grammar.type(arg) == "identifier"
            local = text(arg, ctx)
            next if ctx.decls.has_key?(local) || !file.imports.has_key?(local)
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

  # Keep deferred arrays confined to direct inputs. Schema projections
  # may mutate their own field lists and must never share a pending one.
  private def effect_input_fields(node, ctx)
    if ctx.grammar.type(node) == "identifier" && (file = ctx.effect_bindings.try(&.file))
      name = text(node, ctx)
      if file.imports.has_key?(name) && !ctx.decls.has_key?(name) && !ctx.shadowed?(node, name)
        return file.pending[name] ||= [] of String
      end
    end
    schema_fields(node, ctx)
  end

  def effect_schema_exports(source, path, requested)
    fields = {} of String => Array(String)
    TreeSitter.parse_js_family(source, path) do |root|
      ctx = Context.new(source, root, path)
      ctx.effect_bindings = EffectBindings.new(source)
      exports = Set(String).new
      each_top_level(root, ctx, exports) { |name, node| ctx.decls[name] = node if name }
      requested.each do |name|
        next unless exports.includes?(name) && ctx.constants.includes?(name)
        node = ctx.decls[name]
        next unless effect_operation(node, "Schema", ctx) == "Struct"
        fields[name] = schema_fields(node, ctx)
      end
    end
    fields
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
