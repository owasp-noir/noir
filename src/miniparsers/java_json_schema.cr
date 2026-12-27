require "../models/endpoint"

module Noir
  # JSON shape resolution for Java binding types. Only the active expansion
  # shares a path. Object properties belong to their individual parameters.
  module TreeSitterJavaParameterExtractor
    # Depth alone does not bound a DTO graph with high fan-out. Reserve
    # complete nested objects before descending. Once the budget runs out
    # keep their object shape and all top-level parameters.
    private class SchemaPath
      getter ancestors : Array(String)
      @remaining = 4096

      def initialize(@ancestors = [] of String)
      end

      def reserve?(count : Int32) : Bool
        return false if count > @remaining
        @remaining -= count
        true
      end
    end

    private MAX_SCHEMA_DEPTH = 8
    private UPPER_BOUND      = /\A\?\s*extends\s+(.+)\z/m

    # Scalar schemas carry no mutable arrays or per-field state.
    private INTEGER_SCHEMA = ParamSchema.new("integer")
    private NUMBER_SCHEMA  = ParamSchema.new("number")
    private BOOLEAN_SCHEMA = ParamSchema.new("boolean")
    private STRING_SCHEMA  = ParamSchema.new("string")

    private def json_schema(type_name : String, class_fields : Hash(String, Array(FieldInfo)), path : SchemaPath? = nil, depth : Int32 = 0) : ParamSchema?
      return if depth > MAX_SCHEMA_DEPTH
      type_name = type_name.strip
      return STRING_SCHEMA if type_name == "byte[]" || type_name == "char[]"
      if type_name.starts_with?('?')
        bound = type_name.match(UPPER_BOUND) || return
        return json_schema(bound[1], class_fields, path, depth + 1)
      end
      if element = type_name.rchop?("[]")
        return ParamSchema.new("array", items: json_schema(element, class_fields, path, depth + 1))
      end

      if type_name.ends_with?('>') && (open = type_name.index('<'))
        wrapper = type_name[...open].rstrip
        element = type_name[(open + 1)...-1].strip
        return if class_fields.has_key?(wrapper)
        return ParamSchema.new("object") if map_type?(wrapper)
        if reference_type?(wrapper)
          return json_schema(element, class_fields, path, depth + 1)
        end
        return unless collection_type?(wrapper)
        return ParamSchema.new("array", items: json_schema(element, class_fields, path, depth + 1))
      end

      unless class_fields.has_key?(type_name)
        scalar = scalar_schema(type_name)
        return scalar if scalar
        return ParamSchema.new("object") if map_type?(type_name)
        return ParamSchema.new("array") if collection_type?(type_name)
      end
      key = dto_key(class_fields, type_name, qualified_only: true) || return
      path ||= SchemaPath.new
      if !type_name.includes?('.') && (owner = path.ancestors.last?)
        key = member_type_key(class_fields, owner, type_name) || key
      end
      fields = class_fields[key]
      # A nested DTO may have both a simple and an enclosing-class key.
      return if path.ancestors.any? { |parent| fields.same?(class_fields[parent]) }
      return ParamSchema.new("object") unless path.reserve?(fields.size)
      path.ancestors << key
      properties = Array(Param).new(fields.size)
      fields.each do |field|
        next if field.json_ignored?
        param = Param.new(field.json_name, literal_default(field), "json")
        param.schema = json_schema(field.type_name, class_fields, path, depth + 1)
        properties << param
      end
      path.ancestors.pop
      ParamSchema.new("object", properties: properties)
    end

    # Search the declaring type and its enclosing types before using the
    # simple-name alias, which can refer to another class's member.
    private def member_type_key(class_fields : Hash(String, Array(FieldInfo)), owner : String, name : String) : String?
      loop do
        scoped = "#{owner}.#{name}"
        return scoped if class_fields.has_key?(scoped)
        dot = owner.rindex('.') || return
        owner = owner[...dot]
      end
    end

    private def map_type?(name : String) : Bool
      case name.lchop("java.util.")
      when "Map", "HashMap", "LinkedHashMap", "SortedMap", "TreeMap", "NavigableMap"
        true
      else
        false
      end
    end

    private def collection_type?(name : String) : Bool
      return true if name == "Iterable" || name == "java.lang.Iterable"
      case name.lchop("java.util.")
      when "List", "Set", "Collection", "ArrayList", "HashSet",
           "LinkedList", "LinkedHashSet", "SortedSet", "NavigableSet", "TreeSet",
           "Queue", "Deque", "ArrayDeque", "PriorityQueue"
        true
      else
        false
      end
    end

    private def scalar_schema(type_name : String) : ParamSchema?
      case type_name
      when "String", "java.lang.String", "char", "Character", "java.lang.Character",
           "UUID", "java.util.UUID", "URI", "java.net.URI", "URL", "java.net.URL",
           "StringBuilder", "StringBuffer", "java.lang.StringBuilder", "java.lang.StringBuffer"
        STRING_SCHEMA
      when "boolean", "Boolean", "java.lang.Boolean", "AtomicBoolean", "java.util.concurrent.atomic.AtomicBoolean"
        BOOLEAN_SCHEMA
      when "byte", "short", "int", "long", "Byte", "Short", "Integer", "Long", "BigInteger",
           "java.lang.Byte", "java.lang.Short", "java.lang.Integer", "java.lang.Long", "java.math.BigInteger",
           "OptionalInt", "OptionalLong", "java.util.OptionalInt", "java.util.OptionalLong",
           "AtomicInteger", "AtomicLong", "java.util.concurrent.atomic.AtomicInteger", "java.util.concurrent.atomic.AtomicLong"
        INTEGER_SCHEMA
      when "float", "double", "Float", "Double", "BigDecimal", "java.lang.Float", "java.lang.Double",
           "java.math.BigDecimal", "Number", "java.lang.Number", "OptionalDouble", "java.util.OptionalDouble"
        NUMBER_SCHEMA
      end
    end

    # Keep the qualifier when resolving the element of a wrapped body.
    # An unknown generic or a lower bound provides no concrete DTO type.
    ENTITY_BODY_TYPE = /\A(?:org\.springframework\.http\.)?(?:HttpEntity|RequestEntity)\s*</

    private def collection_element_type(type_name : String, class_fields : Hash(String, Array(FieldInfo))) : String
      base = type_name.strip
      MAX_SCHEMA_DEPTH.times do
        if base.starts_with?('?')
          bound = base.match(UPPER_BOUND) || break
          base = bound[1].strip
          next
        end
        if item = base.rchop?("[]")
          base = item.rstrip
          next
        end
        break unless base.ends_with?('>') && (open = base.index('<'))
        wrapper = base[...open].rstrip
        break if class_fields.has_key?(wrapper)
        break unless collection_type?(wrapper) || reference_type?(wrapper) ||
                     {"Mono", "Flux", "reactor.core.publisher.Mono", "reactor.core.publisher.Flux",
                      "HttpEntity", "RequestEntity", "org.springframework.http.HttpEntity", "org.springframework.http.RequestEntity"}.includes?(wrapper)
        base = base[(open + 1)...-1].strip
      end
      base
    end

    private def reference_type?(wrapper : String) : Bool
      {"Optional", "java.util.Optional", "AtomicReference", "java.util.concurrent.atomic.AtomicReference"}.includes?(wrapper)
    end
  end
end
