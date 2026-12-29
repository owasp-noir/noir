require "json"
require "../utils/path_scope"

module Noir::TSContractExtractor
  # Keep value exports separate from type-only re-exports. Named exports
  # take precedence over stars, even when the value isn't an Effect group.
  class EffectExports
    getter direct = Set(String).new
    getter named = {} of String => Tuple(String, String)
    getter stars = [] of String
  end

  def effect_exports(source, path)
    exports = EffectExports.new
    TreeSitter.parse_js_family(source, path) do |root|
      # Most index files only forward exports. Build declaration and
      # import tables only if local values can participate.
      grammar = GRAMMARS[TreeSitter.js_family_language(path)]
      if effect_local_exports?(root, grammar)
        ctx = Context.new(source, root, path)
        file = EffectFile.new
        ctx.effect_bindings = EffectBindings.new(source, file)
        each_top_level(root, ctx, exports.direct) { |_, _| }
      end
      TreeSitter.each_named_child(root) do |stmt|
        next unless grammar.type(stmt) == "export_statement"
        next if TreeSitter.field(stmt, "declaration") || EffectBindings.type_keyword?(stmt)
        from = TreeSitter.field(stmt, "source").try { |node| TreeSitter.decode_string_literal(node, source) }
        LibTreeSitter.ts_node_child_count(stmt).times do |i|
          clause = LibTreeSitter.ts_node_child(stmt, i)
          case grammar.type(clause)
          when "*"
            exports.stars << from if from
          when "export_clause"
            TreeSitter.each_named_arg(clause) do |spec|
              next if EffectBindings.type_keyword?(spec)
              id = TreeSitter.field(spec, "name") || next
              local = TreeSitter.node_text(id, source)
              name = TreeSitter.field(spec, "alias").try { |node| TreeSitter.node_text(node, source) } || local
              if from
                exports.named[name] = {from, local}
              elsif imported = file.try(&.imports[local]?)
                exports.named[name] = imported
              else
                exports.direct << name
              end
            end
          end
        end
      end
    end
    exports
  end

  private def effect_local_exports?(root, grammar)
    TreeSitter.each_named_child(root) do |stmt|
      case grammar.type(stmt)
      when "import_statement" then return true
      when "export_statement" then return true if TreeSitter.field(stmt, "declaration")
      end
    end
    false
  end

  class EffectProject
    getter requested = {} of String => Set(String)
    @targets = {} of String => Array(Tuple(String, Array(String)))
    @factories = {} of String => Array(Tuple(String, Array(String)))
    @modules = {} of String => EffectExports
    @leaves = Set(String).new
    @dependencies = {} of Tuple(String, String) => String?
    @workspaces = {} of Tuple(String, String) => String?
    @manifests = [] of String
    @index = {} of String => String
    @visits = 0

    def initialize(paths : Array(String), @files : Hash(String, EffectFile), @read : Proc(String, String)? = nil,
                   @on_error : Proc(String, Exception, Nil)? = nil, *,
                   @registered : Proc(String, String?)? = nil)
      return unless @files.any? { |_, file| !file.mounts.empty? || !file.pending.empty? || !file.spreads.empty? }
      # The analyzer already has a normalized scan index, so it only
      # passes the workspace manifests. Standalone callers supply paths.
      @index = Hash(String, String).new(initial_capacity: paths.size) unless @registered
      Noir::PathScope.with_pinned_cwd do
        paths.each do |path|
          expanded = Noir::PathScope.expand(path)
          @index[expanded] = path unless @registered
          @manifests << expanded if expanded.ends_with?("/package.json")
        end
      end
      @files.each do |path, file|
        file.imports.each do |local, (from, name)|
          prefixes = file.mounts[local]?
          fields = file.pending[local]?
          spreads = file.spreads[local]?
          next unless prefixes || fields || spreads
          target = dependency(path, from) || next
          next if target == path
          @visits = 0
          resolved = lookup(target, name, 0)
          next unless resolved.is_a?(Tuple)
          target, name = resolved
          if prefixes && (group = @files[target]?)
            (group.prefixes[name] ||= Set(String).new).concat(prefixes)
          end
          if fields || spreads
            (@requested[target] ||= Set(String).new) << name
            (@targets[target] ||= [] of Tuple(String, Array(String))) << {name, fields} if fields
            if spreads
              targets = @factories[target] ||= [] of Tuple(String, Array(String))
              spreads.each { |list| targets << {name, list} }
            end
          end
        end
      end
    end

    def register(path, schemas)
      @targets[path]?.try &.each do |name, fields|
        schemas.structs[name]?.try { |values| fields.concat(values) }
      end
      @factories[path]?.try &.each do |name, fields|
        schemas.factories[name]?.try { |values| fields.concat(values) }
      end
    end

    # A missing star branch could conceal another definition. Distinguish
    # that uncertainty from a module known not to export the requested name.
    private def lookup(path, name, depth) : (Tuple(String, String) | Symbol)?
      return if depth > MAX_ALIAS_DEPTH || (@visits += 1) > 256
      if file = @files[path]?
        return {path, name} if file.direct.includes?(name)
        return :absent unless file.forwards?
      end
      reader = @read || return {path, name}
      unless mod = @modules[path]?
        return {path, name} if depth == 0 && @leaves.includes?(path)
        source = reader.call(path)
        return if source.empty?
        # Direct schemas will be checked by effect_schema_exports. Only
        # a star search needs proof that a leaf lacks a particular name.
        if depth == 0 && !source.matches?(/\bexport\s*[{*\/]/)
          @leaves << path
          return {path, name}
        end
        begin
          mod = @modules[path] = TSContractExtractor.effect_exports(source, path)
        rescue ex
          handler = @on_error || raise ex
          handler.call(path, ex)
          return
        end
      end
      return {path, name} if mod.direct.includes?(name)
      if forward = mod.named[name]?
        target = dependency(path, forward[0]) || return
        return lookup(target, forward[1], depth + 1)
      end
      found = nil
      mod.stars.each do |from|
        target = dependency(path, from) || return
        candidate = lookup(target, name, depth + 1) || return
        next if candidate == :absent
        return if found && found != candidate
        found = candidate
      end
      found || :absent
    end

    private def registered_path(path)
      if lookup = @registered
        lookup.call(path)
      else
        @index[path]?
      end
    end

    # All names imported from the same module share one path lookup,
    # including unresolved and ambiguous paths. Cache only within a scan.
    private def dependency(path, from)
      return if from.includes?('\0')
      dir = File.dirname(path)
      key = {dir, from}
      @dependencies.fetch(key) do
        @dependencies[key] = if from.starts_with?("./") || from.starts_with?("../")
                               resolve(File.expand_path(from, dir))
                             elsif from.starts_with?('@') && !@manifests.empty?
                               workspace_entry(dir, from)
                             end
      end
    end

    # Resolve only an explicit workspace dependency with a unique sibling
    # package and a declared mapping from TypeScript source to the JS entry.
    private def workspace_entry(dir, from)
      reader = @read || return
      dir = Noir::PathScope.expand(dir)
      MAX_ALIAS_DEPTH.times do
        if manifest = registered_path(File.join(dir, "package.json"))
          key = {manifest, from}
          return @workspaces.fetch(key) do
            @workspaces[key] = sibling_entry(dir, manifest, from, reader)
          end
        end
        dir = File.dirname(dir)
      end
      nil
    end

    private def sibling_entry(dir, manifest, from, reader)
      dependency = JSON.parse(reader.call(manifest)).dig?("dependencies", from).try(&.as_s?)
      return unless dependency.try(&.starts_with?("workspace:"))
      parent = File.dirname(dir)
      entry = nil
      @manifests.each do |key|
        folder = File.dirname(key)
        next unless File.dirname(folder) == parent
        file = registered_path(key) || return
        info = JSON.parse(reader.call(file))
        next unless info["name"]?.try(&.as_s?) == from
        return if entry
        main = info.dig?("exports", ".", "import").try(&.as_s?)
        return unless main
        config = registered_path(File.join(folder, "tsconfig.build.json")) || return
        options = JSON.parse(reader.call(config))["compilerOptions"]?
        return unless options
        root = options["rootDir"]?.try(&.as_s?) || return
        output = options["outDir"]?.try(&.as_s?) || return
        return unless root.matches?(/\A[\w-]+\z/) && output.matches?(/\A[\w-]+\z/)
        return unless main == "./#{output}/index.js"
        entry = registered_path(File.join(folder, root, "index.ts")) || return
      end
      entry
    rescue JSON::ParseException | TypeCastError
      nil
    end

    # TypeScript sources commonly use the emitted JS extension. Ambiguous
    # siblings are safer left unlinked than assigned a different API's prefix.
    private def resolve(path)
      ext = File.extname(path)
      extensions = case ext
                   when ".js"  then {".ts", ".tsx", ".js", ".jsx"}
                   when ".mjs" then {".mts", ".mjs"}
                   when ".cjs" then {".cts", ".cjs"}
                   when ".ts", ".tsx", ".mts", ".cts", ".jsx"
                     return registered_path(path)
                   else
                     # A dot can be part of the module name (items.group.ts).
                     {".ts", ".tsx", ".js", ".jsx", "/index.ts", "/index.tsx", "/index.js", "/index.jsx"}
                   end
      base = ext.in?(".js", ".mjs", ".cjs") ? path.rchop(ext) : path
      match = nil
      extensions.each do |suffix|
        next unless candidate = registered_path(base + suffix)
        return if match
        match = candidate
      end
      match
    end
  end

  class EffectSchemas
    getter structs = {} of String => Array(String)
    getter factories = {} of String => Array(String)
  end

  def effect_schema_exports(source, path, requested)
    fields = EffectSchemas.new
    TreeSitter.parse_js_family(source, path) do |root|
      ctx = Context.new(source, root, path)
      ctx.effect_bindings = EffectBindings.new(source)
      exports = Set(String).new
      each_top_level(root, ctx, exports) { |name, node| ctx.decls[name] = node if name }
      requested.each do |name|
        next unless exports.includes?(name) && ctx.constants.includes?(name)
        node = ctx.decls[name]
        if ctx.grammar.type(node) == "arrow_function"
          body = TreeSitter.field(node, "body") || next
          ctx.nested_effect = true
          next unless effect_operation(body, "Schema", ctx) == "Struct"
          obj = first_arg(body, ctx) || next
          next unless ctx.grammar.type(obj) == "object"
          fields.factories[name] = schema_fields(body, ctx)
        elsif effect_operation(node, "Schema", ctx) == "Struct"
          fields.structs[name] = schema_fields(node, ctx)
        end
      end
    end
    fields
  end
end
