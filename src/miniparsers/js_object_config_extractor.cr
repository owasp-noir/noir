require "../ext/tree_sitter/tree_sitter"
require "./js_static_string"

module Noir
  # Extracts declarative object-literal configs out of JS/TS sources.
  #
  # Several frameworks describe their HTTP surface as a plain object
  # rather than as route calls — Payload CMS collections
  # (`{ slug, fields }`) and Strapi route files (`{ routes: [...] }`)
  # among them. Both are read the same way: find the object literals
  # that carry a known set of keys and decode them into Crystal data.
  #
  # The search is a depth-first sweep for *any* `object` node holding the
  # required keys, deliberately not a match on the `export const X = {…}`
  # declaration spine. That makes it indifferent to how the object is
  # declared, which in the wild means all of:
  #
  # ```
  # export const Posts: CollectionConfig = { slug: 'posts', fields: [] }
  # export const Posts = { slug: 'posts', fields: [] } satisfies CollectionConfig
  # export default buildConfig({ collections: [{ slug: 'posts', fields: [] }] })
  # module.exports = { slug: 'posts', fields: [] }
  # ```
  #
  # TypeScript is parsed with its own grammar (`parse_js_family`), so
  # `as` / `satisfies` wrappers are peeled off values, not stripped from
  # the source.
  module JSObjectConfigExtractor
    extend self

    alias ConfigValue = String | Float64 | Bool | Array(ConfigValue) | Hash(String, ConfigValue)?

    # Guards against pathological nesting in generated configs.
    MAX_VALUE_DEPTH    =  12
    SMALL_OBJECT_BYTES = 256

    # A spread or computed key may override any earlier property. Keep the
    # explicit values for consumers that use them as evidence, and track
    # which keys a later literal assignment resolves again.
    private class ObjectLiteral < Hash(String, ConfigValue)
      @keys_after_dynamic_key : Set(String)?

      def dynamic_key!
        @keys_after_dynamic_key = Set(String).new
      end

      def []=(key : String, value : ConfigValue)
        @keys_after_dynamic_key.try &.add(key)
        super
      end

      def uncertain?(key : String) : Bool
        @keys_after_dynamic_key.try { |keys| !keys.includes?(key) } || false
      end
    end

    struct ConfigObject
      getter data : Hash(String, ConfigValue)
      # 1-based, for `PathInfo`.
      getter line : Int32

      def initialize(@data : Hash(String, ConfigValue), @line : Int32)
      end

      def [](key : String) : ConfigValue
        @data[key]?
      end

      def string(key : String) : String?
        value = @data[key]?
        value.is_a?(String) ? value : nil
      end

      # Routing needs a complete final value. A later spread or unknown key
      # can replace an earlier literal even though it remains useful evidence.
      def resolved_string(key : String) : String?
        return if @data.is_a?(ObjectLiteral) && @data.as(ObjectLiteral).uncertain?(key)
        string(key)
      end

      def bool(key : String) : Bool?
        value = @data[key]?
        value.is_a?(Bool) ? value : nil
      end

      def array(key : String) : Array(ConfigValue)?
        value = @data[key]?
        value.is_a?(Array(ConfigValue)) ? value : nil
      end

      def hash(key : String) : Hash(String, ConfigValue)?
        value = @data[key]?
        value.is_a?(Hash(String, ConfigValue)) ? value : nil
      end

      # For optional boolean-or-object settings, an unresolved expression
      # or spread may enable the flag at runtime. An absent property in a
      # fully literal object takes the framework default (disabled).
      def possibly_enabled?(*path : String) : Bool
        object = @data
        path.each_with_index do |key, index|
          return true if object.is_a?(ObjectLiteral) && object.uncertain?(key)
          return false unless object.has_key?(key)
          value = object[key]
          return true if value.nil? # present, but not statically resolved
          return value != false if index == path.size - 1
          return false unless value.is_a?(Hash(String, ConfigValue))
          object = value
        end
        false
      end

      def truthy?(key : String) : Bool
        value = @data[key]?
        case value
        when Bool then value
        when Nil  then false
        else           true
        end
      end
    end

    # Returns every object literal in `source` carrying all of
    # `required_keys`. Once an object matches, its own subtree is not
    # searched again — otherwise a nested config would surface twice.
    def extract(source : String, required_keys : Array(String), path : String = "") : Array(ConfigObject)
      found = [] of ConfigObject
      return found if source.empty? || required_keys.empty?

      Noir::TreeSitter.parse_js_family(source, path) do |root|
        walk(root, source, required_keys.uniq, found, 0)
      end
      found
    end

    private def walk(node : LibTreeSitter::TSNode, source : String,
                     required_keys : Array(String), found : Array(ConfigObject), depth : Int32)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH

      if Noir::TreeSitter.node_type(node) == "object" && required_object_candidate?(node, source, required_keys)
        data = decode_object(node, source, 0)
        if required_keys.all? { |key| data.has_key?(key) }
          found << ConfigObject.new(data, Noir::TreeSitter.node_start_row(node) + 1)
          # Matched objects are terminal: descending would re-report the
          # same config from an inner object that happens to repeat the
          # required keys.
          return
        end
      end

      Noir::TreeSitter.each_named_child(node) do |child|
        walk(child, source, required_keys, found, depth + 1)
      end
    end

    private def required_object_candidate?(node : LibTreeSitter::TSNode, source : String, required_keys : Array(String)) : Bool
      remaining = required_keys.size
      matched = nil.as(Set(String)?)
      Noir::TreeSitter.each_named_child(node) do |entry|
        key = case Noir::TreeSitter.node_type(entry)
              when "pair"
                pair_key(entry, source)
              when "shorthand_property_identifier"
                Noir::TreeSitter.node_text(entry, source)
              when "method_definition"
                name = Noir::TreeSitter.field(entry, "name")
                if name
                  if Noir::TreeSitter.node_type(name) == "computed_property_name"
                    Noir::TreeSitter.first_named_arg(name).try { |expression| JSStaticString.value(expression, source) }
                  elsif Noir::TreeSitter.node_type(name) == "string"
                    decode_string(name, source)
                  else
                    Noir::TreeSitter.node_text(name, source)
                  end
                end
              end
        if key && required_keys.includes?(key)
          # Decode small candidates once instead of scanning every key twice.
          # The caller still checks the complete decoded shape before yielding.
          size = LibTreeSitter.ts_node_end_byte(node) - LibTreeSitter.ts_node_start_byte(node)
          return true if size <= SMALL_OBJECT_BYTES
          seen = matched ||= Set(String).new
          remaining -= 1 if seen.add?(key)
          return true if remaining == 0
        end
      end
      false
    end

    private def decode_object(node : LibTreeSitter::TSNode, source : String, depth : Int32) : Hash(String, ConfigValue)
      data = ObjectLiteral.new
      return data if depth > MAX_VALUE_DEPTH

      Noir::TreeSitter.each_named_child(node) do |pair|
        if Noir::TreeSitter.node_type(pair) == "spread_element"
          data.dynamic_key!
          next
        end
        # `{ path: "/x", handler }`: the key is present, its value unknown.
        if Noir::TreeSitter.node_type(pair) == "shorthand_property_identifier"
          data[Noir::TreeSitter.node_text(pair, source)] = nil
          next
        end
        # `"GET /hi"(req, res) { … }`: method shorthand, value unknown.
        if Noir::TreeSitter.node_type(pair) == "method_definition"
          if name = Noir::TreeSitter.field(pair, "name")
            if Noir::TreeSitter.node_type(name) == "computed_property_name"
              key = Noir::TreeSitter.first_named_arg(name).try { |expression| JSStaticString.value(expression, source) }
              if key
                data[key] = nil
              else
                data.dynamic_key!
              end
            else
              key = Noir::TreeSitter.node_type(name) == "string" ? decode_string(name, source) : Noir::TreeSitter.node_text(name, source)
              data[key] = nil if key
            end
          end
          next
        end
        next unless Noir::TreeSitter.node_type(pair) == "pair"
        key = pair_key(pair, source)
        unless key
          data.dynamic_key!
          next
        end
        value = Noir::TreeSitter.field(pair, "value")
        data[key] = value ? decode_value(value, source, depth + 1) : nil
      end

      data
    end

    private def pair_key(pair : LibTreeSitter::TSNode, source : String) : String?
      key = Noir::TreeSitter.field(pair, "key")
      name = if key
               case Noir::TreeSitter.node_type(key)
               when "property_identifier", "identifier"
                 Noir::TreeSitter.node_text(key, source)
               when "number"
                 raw = Noir::TreeSitter.node_text(key, source)
                 raw if raw.matches?(/\A(?:0|[1-9][0-9]*)\z/)
               when "string"
                 decode_string(key, source)
               when "computed_property_name"
                 Noir::TreeSitter.first_named_arg(key).try { |expression| JSStaticString.value(expression, source) }
               end
             end
      name
    end

    private def decode_value(node : LibTreeSitter::TSNode, source : String, depth : Int32) : ConfigValue
      return if depth > MAX_VALUE_DEPTH

      node = Noir::TreeSitter.unwrap_expression(node)
      case Noir::TreeSitter.node_type(node)
      when "string", "template_string"
        decode_string(node, source)
      when "number"
        Noir::TreeSitter.node_text(node, source).to_f?
      when "true"
        true
      when "false"
        false
      when "null", "undefined"
        nil
      when "array"
        items = [] of ConfigValue
        Noir::TreeSitter.each_named_arg(node) do |elem|
          items << decode_value(elem, source, depth + 1)
        end
        items
      when "object"
        decode_object(node, source, depth)
      end
      # Anything else — arrow functions, identifiers, calls, spreads —
      # carries no value we can resolve statically, so the case falls
      # through to nil. The key is still recorded, so `has_key?` sees it.
    end

    private def decode_string(node : LibTreeSitter::TSNode, source : String) : String?
      JSStaticString.value(node, source)
    end
  end
end
