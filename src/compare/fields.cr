require "./routes"
require "../models/request_schema_diff"

module Noir::Compare
  record Field, name : String, location : String, constraints : RequestSchemaDiff::Constraints,
    sources : Array(Location) do
    include JSON::Serializable
  end

  # A missing field is null. Unknown facts on a present field are named in
  # unknown, independently of any confirmed differences on the same field.
  record Difference, code : Field?, spec : Field?, changed : Array(String), unknown : Array(String) do
    include JSON::Serializable
    @[JSON::Field(emit_null: true)]
    @code : Field?
    @[JSON::Field(emit_null: true)]
    @spec : Field?
  end

  class Fields
    getter differences = [] of Difference

    def initialize(@pair : Pair)
      left = @pair.code.params.dup
      right = @pair.spec.params.dup
      aliases = @pair.path_parameters
      # Some adapters only expose a path parameter in the template. Its
      # presence is known even when the schema is not.
      aliases.each do |name, other|
        a = left.any? { |p| p.request_type == "path" && p.name == name }
        b = right.any? { |p| p.request_type == "path" && p.name == other }
        left << Param.new(name, "", "path") if b && !a
        right << Param.new(other, "", "path") if a && !b
      end
      compare(left, right, aliases, "", "")
    end

    private def key(param, aliases)
      name = param.name
      name = aliases.fetch(name, name) if param.request_type == "path"
      name = name.downcase if param.request_type == "header"
      {name, param.request_type}
    end

    private def compare(left, right, aliases, code_prefix, spec_prefix) : Nil
      none = {} of String => String
      code = left.to_h { |p| {key(p, aliases), p} }
      spec = right.to_h { |p| {key(p, none), p} }
      (code.keys & spec.keys).sort!.each do |id|
        compare_field(code[id], spec[id], code_prefix, spec_prefix)
        code.delete(id)
        spec.delete(id)
      end
      # Infer a move only for a single remaining occurrence on each side.
      # Otherwise report presence changes without guessing a correspondence.
      # Header names fold case within headers only. Compare the original
      # spelling across locations, where query and body names are case sensitive.
      a = code.keys.group_by { |id| code[id].name }
      b = spec.keys.group_by { |id| spec[id].name }
      (a.keys & b.keys).sort!.each do |name|
        next unless a[name].size == 1 && b[name].size == 1
        code_id, spec_id = a[name].first, b[name].first
        compare_field(code[code_id], spec[spec_id], code_prefix, spec_prefix)
        code.delete(code_id)
        spec.delete(spec_id)
      end
      code.keys.sort!.each { |id| missing(code[id], code_prefix, true) }
      spec.keys.sort!.each { |id| missing(spec[id], spec_prefix, false) }
    end

    private def observation(param, prefix, route)
      Field.new(prefix + param.name, param.request_type,
        RequestSchemaDiff::Constraints.new(param.required, param.schema), route.locations)
    end

    private def missing(param, prefix, in_code)
      code = observation(param, prefix, @pair.code.route) if in_code
      spec = observation(param, prefix, @pair.spec.route) unless in_code
      @differences << Difference.new(code, spec, ["presence"], [] of String)
    end

    private def compare_field(left, right, code_prefix, spec_prefix, item = false) : Nil
      code = observation(left, code_prefix, @pair.code.route)
      spec = observation(right, spec_prefix, @pair.spec.route)
      a, b = code.constraints, spec.constraints
      changed = [] of String
      unknown = [] of String
      changed << "location" if code.location != spec.location
      check("type", a.data_type, b.data_type, changed, unknown)
      check("required", a.required, b.required, changed, unknown) unless item
      if a.enum_values || b.enum_values
        if a.data_type && b.data_type
          changed << "enum" unless a.enum_values.try(&.to_set) == b.enum_values.try(&.to_set)
        else
          unknown << "enum"
        end
      end

      if (ls = left.schema) && (rs = right.schema) && ls.data_type == rs.data_type
        case ls.data_type
        when "object"
          if (lp = ls.properties) && (rp = rs.properties)
            compare(lp, rp, {} of String => String, "#{code.name}.", "#{spec.name}.")
          else
            unknown << "properties"
          end
        when "array"
          if (li = ls.items) && (ri = rs.items)
            l = Param.new("#{code.name}[]", "", code.location)
            r = Param.new("#{spec.name}[]", "", spec.location)
            l.schema, r.schema = li, ri
            compare_field(l, r, "", "", item: true)
          else
            unknown << "items"
          end
        end
      end
      unless changed.empty? && unknown.empty?
        @differences << Difference.new(code, spec, changed, unknown)
      end
    end

    private def check(axis, a, b, changed, unknown)
      if a.nil? || b.nil?
        unknown << axis
      elsif a != b
        changed << axis
      end
    end
  end
end
