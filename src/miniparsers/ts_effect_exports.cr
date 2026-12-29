require "json"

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
      ctx = Context.new(source, root, path)
      file = EffectFile.new
      bindings = EffectBindings.new(source, file)
      ctx.effect_bindings = bindings
      each_top_level(root, ctx, exports.direct) { |_, _| }
      TreeSitter.each_named_child(root) do |stmt|
        next unless ctx.grammar.type(stmt) == "export_statement"
        next if bindings.type_keyword?(stmt)
        if decl = TreeSitter.field(stmt, "declaration")
          if ctx.grammar.type(decl).in?("function_declaration", "generator_function_declaration", "enum_declaration")
            name = TreeSitter.field(decl, "name") || next
            exports.direct << text(name, ctx)
          end
          next
        end
        from = TreeSitter.field(stmt, "source").try { |node| TreeSitter.decode_string_literal(node, source) }
        LibTreeSitter.ts_node_child_count(stmt).times do |i|
          clause = LibTreeSitter.ts_node_child(stmt, i)
          case ctx.grammar.type(clause)
          when "*"
            exports.stars << from if from
          when "export_clause"
            TreeSitter.each_named_arg(clause) do |spec|
              next if bindings.type_keyword?(spec)
              id = TreeSitter.field(spec, "name") || next
              local = text(id, ctx)
              name = text(TreeSitter.field(spec, "alias") || id, ctx)
              if from
                exports.named[name] = {from, local}
              elsif imported = file.imports[local]?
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

  class EffectProject
    getter requested = {} of String => Set(String)
    @targets = {} of String => Array(Tuple(String, Array(String)))
    @factories = {} of String => Array(Tuple(String, Array(String)))
    @modules = {} of String => EffectExports
    @workspaces = {} of Tuple(String, String) => String?
    @index = {} of String => String
    @visits = 0

    def initialize(paths : Array(String), @files : Hash(String, EffectFile), @read : Proc(String, String)? = nil,
                   @on_error : Proc(String, Exception, Nil)? = nil)
      return unless @files.any? { |_, file| !file.mounts.empty? || !file.pending.empty? || !file.spreads.empty? }
      # Only resolve files selected for this scan. Never open an import.
      paths.each { |path| @index[File.expand_path(path)] = path }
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
      if @files[path]?.try(&.roots.any? { |key, _| key == name })
        return {path, name}
      end
      reader = @read || return {path, name}
      unless mod = @modules[path]?
        source = reader.call(path)
        return if source.empty?
        # Direct schemas will be checked by effect_schema_exports. Only
        # a star search needs proof that a leaf lacks a particular name.
        return {path, name} if depth == 0 && !source.matches?(/\bexport\s*[{*\/]/)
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

    private def dependency(path, from)
      return if from.includes?('\0')
      if from.starts_with?("./") || from.starts_with?("../")
        resolve(@index, File.expand_path(from, File.dirname(path)))
      elsif from.starts_with?('@')
        key = {File.dirname(path), from}
        @workspaces.fetch(key) { @workspaces[key] = workspace_entry(path, from) }
      end
    end

    # Resolve only an explicit workspace dependency with a unique sibling
    # package and a declared mapping from TypeScript source to the JS entry.
    private def workspace_entry(path, from)
      reader = @read || return
      dir = File.dirname(File.expand_path(path))
      MAX_ALIAS_DEPTH.times do
        if manifest = @index[File.join(dir, "package.json")]?
          dependency = JSON.parse(reader.call(manifest)).dig?("dependencies", from).try(&.as_s?)
          return unless dependency.try(&.starts_with?("workspace:"))
          parent = File.dirname(dir)
          entry = nil
          @index.each do |key, file|
            next unless key.ends_with?("package.json") && File.basename(key) == "package.json"
            folder = File.dirname(key)
            next unless File.dirname(folder) == parent
            info = JSON.parse(reader.call(file))
            next unless info["name"]?.try(&.as_s?) == from
            return if entry
            main = info.dig?("exports", ".", "import").try(&.as_s?)
            return unless main
            config = @index[File.join(folder, "tsconfig.build.json")]? || return
            options = JSON.parse(reader.call(config))["compilerOptions"]?
            return unless options
            root = options["rootDir"]?.try(&.as_s?) || return
            output = options["outDir"]?.try(&.as_s?) || return
            return unless root.matches?(/\A[\w-]+\z/) && output.matches?(/\A[\w-]+\z/)
            return unless main == "./#{output}/index.js"
            entry = @index[File.join(folder, root, "index.ts")]? || return
          end
          return entry
        end
        dir = File.dirname(dir)
      end
      nil
    rescue JSON::ParseException | TypeCastError
      nil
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
