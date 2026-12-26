require "./endpoint"

# Compare the request a client could send before a change with the one it
# can send now. Keep the two observations available for callers that care
# about differences in either direction (e.g. comparing code with a spec).
module Noir::RequestSchemaDiff
  extend self

  # A missing side means the field was absent. A present side with nil
  # requiredness or type means the analyzer could not establish that fact.
  struct Constraints
    include JSON::Serializable
    include YAML::Serializable

    getter required : Bool?
    getter data_type : String?
    getter nullable : Bool?
    getter types : Array(String)?
    @[JSON::Field(key: "enum")]
    @[YAML::Field(key: "enum")]
    getter enum_values : Array(ParamSchema::Scalar)?

    def initialize(@required : Bool?, schema : ParamSchema?)
      @data_type = schema.try(&.data_type)
      @enum_values = schema.try(&.enum_values)
      @nullable = schema.try(&.nullable)
      @types = schema.try(&.types)
    end
  end

  struct Change
    include JSON::Serializable
    include YAML::Serializable

    getter name : String
    getter param_type : String
    @[JSON::Field(emit_null: true)]
    @[YAML::Field(emit_null: true)]
    getter before : Constraints?
    @[JSON::Field(emit_null: true)]
    @[YAML::Field(emit_null: true)]
    getter after : Constraints?
    getter classification : String

    def initialize(@name, @param_type, @before, @after, @classification)
    end

    def breaking? : Bool
      classification == "breaking"
    end
  end

  record Result, added : Array(Param), removed : Array(Param), changes : Array(Change)

  def compare(before : Array(Param), after : Array(Param)) : Result
    result = Result.new([] of Param, [] of Param, [] of Change)
    compare_fields(before, after, result, "")
    result
  end

  private def index(params)
    fields = {} of {String, String} => Param
    params.each { |param| fields.put_if_absent({param.name, param.request_type}) { param } }
    fields
  end

  private def compare_fields(before, after, result, prefix : String)
    old_fields = index(before)
    new_fields = index(after)
    new_fields.each do |key, field|
      name = prefix.empty? ? field.name : prefix + field.name
      if old = old_fields[key]?
        compare_schema(name, field.request_type, old.schema, field.schema, old.required, field.required, result)
      else
        result.added << field if prefix.empty?
        presence_change(name, field, true, result)
      end
    end
    old_fields.each do |key, field|
      next if new_fields.has_key?(key)
      result.removed << field if prefix.empty?
      presence_change(prefix + field.name, field, false, result)
    end
  end

  private def presence_change(name, field, added, result)
    # Untyped top-level additions/removals already have a params_added or
    # params_removed entry. No schema information to add to that report.
    return if name == field.name && field.schema.nil? && field.required.nil?

    constraints = Constraints.new(field.required, field.schema)
    if added
      classification = case field.required
                       when true  then "breaking"
                       when false then "compatible"
                       else            "unverified"
                       end
      result.changes << Change.new(name, field.request_type, nil, constraints, classification)
    else
      # No longer reading a field does not establish whether it is rejected.
      result.changes << Change.new(name, field.request_type, constraints, nil, "unverified")
    end
  end

  private def compare_schema(name, location, old, current, was_required, required, result)
    return if old.nil? && current.nil? && was_required == required
    before = Constraints.new(was_required, old)
    after = Constraints.new(required, current)
    if classification = classify(before, after)
      result.changes << Change.new(name, location, before, after, classification)
    end

    # Only descend into containers present on both sides. A newly added
    # optional object can have required children without breaking old clients.
    return unless old && current && old.data_type == current.data_type
    case old.data_type
    when "object"
      left = old.properties
      right = current.properties
      if left && right
        compare_fields(left, right, result, "#{name}.")
      elsif properties = left || right
        # A missing property list can mean an opaque object. An explicitly
        # empty list above, in contrast, establishes that no field was declared.
        unknown = Constraints.new(nil, nil)
        properties.each do |field|
          known = Constraints.new(field.required, field.schema)
          result.changes << Change.new("#{name}.#{field.name}", location,
            left ? known : unknown, right ? known : unknown, "unverified")
        end
      end
    when "array"
      compare_schema("#{name}[]", location, old.items, current.items, nil, nil, result) if old.items || current.items
    end
  end

  # A known restriction wins over missing information on another axis.
  private def classify(before : Constraints, after : Constraints) : String?
    required_changed = before.required != after.required
    type_changed = before.data_type != after.data_type || before.types != after.types
    null_changed = (before.nullable == true) != (after.nullable == true)
    old = before.enum_values
    current = after.enum_values
    enum_changed = old != current
    if enum_changed && old && current
      return "breaking" unless (old - current).empty?
      enum_changed = !(current - old).empty?
    end
    return unless required_changed || type_changed || enum_changed || null_changed
    return "breaking" if null_changed && before.nullable && after.data_type && after.data_type != "null"

    return "breaking" if before.required == false && after.required == true
    if type_changed && before.data_type && after.data_type
      return "breaking" unless accepts_old_type?(before, after)
    end
    if current && !old && before.data_type && before.data_type != "null"
      # Adding an enum limits a known type, except when it still covers
      # every possible boolean value.
      return "breaking" unless before.data_type == "boolean" && current.includes?(true) && current.includes?(false)
    end
    return "unverified" if required_changed && (before.required.nil? || after.required.nil?)
    return "unverified" if type_changed && (before.data_type.nil? || after.data_type.nil?)
    "compatible"
  end

  private def accepts_old_type?(before : Constraints, after : Constraints) : Bool
    # Null-only schemas have no non-null alternatives to check.
    return after.nullable == true if before.data_type == "null"
    if before.types || after.types
      accepted = after.types || [after.data_type]
      return (before.types || [before.data_type]).all? do |type|
        accepted.includes?(type) || (type == "integer" && accepted.includes?("number"))
      end
    end
    # Integer values remain valid numbers. Narrowing a number to integer
    # also preserves an existing enum made up entirely of whole numbers.
    return true if before.data_type == "integer" && after.data_type == "number"
    return false unless before.data_type == "number" && after.data_type == "integer"
    return false unless values = before.enum_values
    values.all? { |value| value.is_a?(Int64) || (value.is_a?(Float64) && value == value.trunc) }
  end
end
