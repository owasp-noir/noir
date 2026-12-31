require "./ts_dto_module"
require "./ts_type_schema"
require "./js_handler_resolver"

module Noir
  # Resolves only symbols visible from the handler. Parsed modules are shared
  # across scan workers, while recursion guards belong to one lookup.
  class TsDtoResolver
    alias Symbol = Tuple(String, String)
    alias MemberOrigin = Tuple(TsDtoModule::Member, String)

    TYPE_NAME = /\A[A-Za-z_$][\w$]*(?:\.[A-Za-z_$][\w$]*)*\z/

    CACHE_LIMIT = 512

    @member_cache = {} of Symbol => Hash(String, MemberOrigin)?
    @schemas = {} of Symbol => ParamSchema?
    @annotations = {} of Symbol => TsDtoModule::Shape?
    @field_cache = {} of Symbol => Array(String)?
    @module_locks = {} of String => Mutex
    @modules = {} of String => TsDtoModule
    @mutex = Mutex.new

    def initialize(@literal_keys : Hash(String, String) = {} of String => String, &@read : String -> String)
    end

    def fields(type : String, path : String) : Array(String)?
      type = type.strip
      key = {path, type}
      found, cached = @mutex.synchronize { {@field_cache.has_key?(key), @field_cache[key]?} }
      return cached.try(&.dup) if found
      value = resolve_fields(type, path)
      stored = @mutex.synchronize { ExtractionResultCache.store_capped(@field_cache, key, value, CACHE_LIMIT) }
      stored.try(&.dup)
    end

    private def resolve_fields(type : String, path : String) : Array(String)?
      active = Set(Symbol).new
      memo = {} of Symbol => Array(String)
      return expand(path, type, active, memo) if type.matches?(TYPE_NAME)

      # Parse a complex annotation with the same rules as a named type alias.
      # In particular, a union of two generic types is not its first member.
      shape = annotation_shape(type, path) || return
      fields_for_shape(shape, path, active, memo)
    rescue
      nil
    end

    # Preserve each member's declaring module when following inherited types.
    def field_metadata(type : String, path : String) : Hash(String, {ParamSchema?, Bool?})
      result = {} of String => {ParamSchema?, Bool?}
      type = type.strip
      key = {path, type}
      found, members = @mutex.synchronize { {@member_cache.has_key?(key), @member_cache[key]?} }
      unless found
        resolved = resolve_members(type, path)
        members = @mutex.synchronize { ExtractionResultCache.store_capped(@member_cache, key, resolved, CACHE_LIMIT) }
      end
      return result unless members
      members.each do |name, (member, file)|
        result[name] = {member_schema(member.enum_name || member.type, file, shadows: member.enum_name ? nil : member.shadows).try(&.detached_copy), member.required}
      end
      result
    end

    private def resolve_members(type : String, path : String) : Hash(String, MemberOrigin)?
      active = Set(Symbol).new
      memo = {} of Symbol => Hash(String, MemberOrigin)
      if type.matches?(TYPE_NAME)
        members_for_symbol(path, type, active, memo)
      elsif shape = annotation_shape(type, path)
        members_for_shape(shape, path, active, memo)
      end
    end

    private def annotation_shape(type : String, path : String) : TsDtoModule::Shape?
      key = {path, type}
      found, cached = @mutex.synchronize { {@annotations.has_key?(key), @annotations[key]?} }
      return cached if found
      table = read_module(path)
      shape = TsDtoModule.parse("type Request = #{type}", "annotation.ts", table.literal_keys, type_names: table.type_names, key_sets: table.key_sets).declarations["Request"]?
      @mutex.synchronize { ExtractionResultCache.store_capped(@annotations, key, shape, CACHE_LIMIT) }
    end

    private def members_for_symbol(path : String, name : String, active : Set(Symbol), memo : Hash(Symbol, Hash(String, MemberOrigin)), factory : Bool = false) : Hash(String, MemberOrigin)?
      file, local = local_symbol(path, name, Set(Symbol).new) || return
      key = {file, factory ? "#{local}()" : local}
      if cached = memo[key]?
        return cached
      end
      return if active.size >= 64 || !active.add?(key)
      begin
        table = read_module(file)
        shape = (factory ? table.factories : table.declarations)[local]? || return
        members = members_for_shape(shape, file, active, memo) || return
        memo[key] = members
      ensure
        active.delete(key)
      end
    end

    private def members_for_shape(shape : TsDtoModule::Shape, file : String, active : Set(Symbol), memo : Hash(Symbol, Hash(String, MemberOrigin))) : Hash(String, MemberOrigin)?
      return unless wrappers_resolved?(shape, file)
      result = {} of String => MemberOrigin
      shape.bases.each do |base|
        inherited = members_for_symbol(file, base.name, active, memo, base.factory)
        if !inherited && (fallback = base.fallback)
          inherited = members_for_shape(fallback, file, active, memo)
        end
        return unless inherited
        inherited.each do |name, (member, origin)|
          next if base.pick.try { |keys| !keys.includes?(name) } || base.omit.includes?(name)
          required = base.required
          member = member.copy_with(required: required) unless required.nil?
          result[name] = {member, origin}
        end
      end
      shape.members.each { |name, member| result[name] = {member, file} }
      result
    end

    private def member_schema(type : String?, path : String, depth : Int32 = 0, shadows : Set(String)? = nil) : ParamSchema?
      return unless type
      return if shadows.try(&.includes?(type.strip))
      return read_member_schema(type, path, depth, shadows) if depth > 0 || shadows
      type = type.strip
      key = {path, type}
      found, cached = @mutex.synchronize { {@schemas.has_key?(key), @schemas[key]?} }
      return cached if found
      schema = read_member_schema(type, path, depth)
      @mutex.synchronize { ExtractionResultCache.store_capped(@schemas, key, schema, CACHE_LIMIT) }
    end

    private def read_member_schema(type : String, path : String, depth : Int32, shadows : Set(String)? = nil) : ParamSchema?
      return if depth > 8
      type = type.strip
      return ParamSchema.new(type) if type.in?("number", "string", "boolean")
      if !type.matches?(TYPE_NAME) || type.in?("true", "false", "null")
        names = read_module(path).type_names
        names = names | shadows if shadows
        return TsTypeSchema.parse(type, names) { |name| member_schema(name, path, depth + 1, shadows) }
      end
      file, name = local_symbol(path, type, Set(Symbol).new) || return
      table = read_module(file)
      if target = table.aliases[name]?
        return if table.generic_aliases.includes?(name)
        return member_schema(target, file, depth + 1)
      end
      values = table.enums[name]? || return
      kinds = values.map do |value|
        case value
        when String  then "string"
        when Int64   then "integer"
        when Float64 then "number"
        else              return
        end
      end.uniq!
      kinds = ["number"] if kinds.all?(&.in?("integer", "number")) && kinds.includes?("number")
      ParamSchema.new(kinds.first, enum_values: values, types: kinds.size > 1 ? kinds : nil)
    end

    private def read_module(path : String) : TsDtoModule
      cached = @mutex.synchronize { @modules[path]? }
      return cached if cached
      lock = @mutex.synchronize { @module_locks[path] ||= Mutex.new }
      lock.synchronize do
        cached = @mutex.synchronize { @modules[path]? }
        return cached if cached
        parsed = begin
          TsDtoModule.parse(@read.call(path), path, @literal_keys)
        rescue
          TsDtoModule.new
        end
        @mutex.synchronize do
          @modules[path] = parsed
          @module_locks.delete(path)
        end
        parsed
      end
    end

    private def expand(path : String, name : String, active : Set(Symbol), memo : Hash(Symbol, Array(String)), factory : Bool = false) : Array(String)?
      file, local = local_symbol(path, name, Set(Symbol).new) || return
      key = {file, factory ? "#{local}()" : local}
      if cached = memo[key]?
        return cached
      end
      return if active.size >= 64 || !active.add?(key)
      begin
        table = read_module(file)
        shape = (factory ? table.factories : table.declarations)[local]? || return
        fields = fields_for_shape(shape, file, active, memo) || return
        memo[key] = fields
      ensure
        active.delete(key)
      end
    end

    private def wrappers_resolved?(shape : TsDtoModule::Shape, file : String) : Bool
      shape.wrappers.each do |wrapper|
        target, fn = local_symbol(file, wrapper.name, Set(Symbol).new) || return false
        return false unless read_module(target).wrappers[fn]? == wrapper.raw_shape
      end
      true
    end

    private def fields_for_shape(shape : TsDtoModule::Shape, file : String, active : Set(Symbol), memo : Hash(Symbol, Array(String))) : Array(String)?
      return unless wrappers_resolved?(shape, file)
      fields = shape.fields.dup
      shape.bases.each do |base|
        inherited = expand(file, base.name, active, memo, base.factory)
        if !inherited && (fallback = base.fallback)
          inherited = fields_for_shape(fallback, file, active, memo)
        end
        return unless inherited
        if pick = base.pick
          inherited &= pick
        end
        fields |= inherited - base.omit
      end
      fields
    end

    private def local_symbol(path : String, name : String, visited : Set(Symbol)) : Symbol?
      table = read_module(path)
      return {path, name} if table.declarations.has_key?(name) || table.aliases.has_key?(name) || table.factories.has_key?(name) || table.wrappers.has_key?(name) || table.enums.has_key?(name)
      root, _, member = name.partition('.')
      binding = table.imports[root]? || return
      target = binding.source.try { |src| JSHandlerResolver.resolve_specifier(path, src) } || return
      if binding.name == "*"
        return if member.empty?
        exported_symbol(target, member, visited)
      elsif member.empty?
        exported_symbol(target, binding.name, visited)
      end
    end

    private def exported_symbol(path : String, name : String, visited : Set(Symbol)) : Symbol?
      key = {path, name}
      return if visited.size >= 64 || !visited.add?(key)
      table = read_module(path)
      if binding = table.exports[name]?
        source = binding.source || return local_symbol(path, binding.name, visited)
        target = JSHandlerResolver.resolve_specifier(path, source) || return
        return exported_symbol(target, binding.name, visited)
      end
      return if name == "default"
      found = nil.as(Symbol?)
      table.stars.each do |source|
        target = JSHandlerResolver.resolve_specifier(path, source) || next
        symbol = exported_symbol(target, name, visited) || next
        return if found && found != symbol
        found = symbol
      end
      found
    end
  end
end
