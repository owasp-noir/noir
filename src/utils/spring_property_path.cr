# Resolves Spring `${property:default}` placeholders in any mapping path.
# Nested placeholders are resolved from the inside out, matching Spring's
# PropertySourcesPlaceholderConfigurer behaviour at a best-effort level.
module SpringPropertyPath
  extend self

  def resolve(path : String, properties : Hash(String, String) = {} of String => String, environment : Hash(String, String)? = nil) : String
    substitute(path, properties, "", environment)
  end

  # Read missing values distinctly from a configured empty string. An outer
  # property can discard an unread inner default. Preserve the original
  # substitution when a missing value itself contributed to a property key.
  def resolve_with_status(path : String, properties : Hash(String, String), environment : Hash(String, String)? = nil) : Tuple(String, Bool)
    return {path, false} unless path.includes?("${")
    missing = "\u{FDD0}"
    value = resolve(path, properties, environment)
    checked = substitute(path, properties, missing, environment)
    {value, checked != value || value.includes?("${")}
  end

  # Boot binds canonical keys without dashes. Spring's fallback also
  # accepts underscores in place of both dots and dashes.
  private def environment_value(key : String, environment : Hash(String, String)) : String?
    if value = environment[key]?
      return value
    end
    name = key.upcase.tr(".", "_")
    return environment[name]? unless name.includes?('-')
    environment[name.delete('-')]? || environment[name.tr("-", "_")]?
  end

  private def substitute(path : String, properties : Hash(String, String), missing : String, environment : Hash(String, String)?) : String
    return path unless path.includes?("${")

    result = path
    100.times do
      match = result.match(/\$\{([^{}]+)\}/)
      break unless match

      expression = match[1]
      colon_idx = expression.index(':')
      property_key, default_value = if colon_idx
                                      {expression[0...colon_idx], expression[colon_idx + 1..-1]}
                                    else
                                      {expression, missing}
                                    end

      override = environment_value(property_key, environment) if environment && !environment.empty?
      value = override || properties[property_key]? || default_value
      result = result.sub("${#{expression}}", value)
    end

    result
  end
end
