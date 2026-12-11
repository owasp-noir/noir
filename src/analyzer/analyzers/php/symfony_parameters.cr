require "yaml"

# Symfony container parameters (`parameters:` in the YAML under an app's
# `config/`) and FrameworkBundle's Router step that replaces `%name%` in a
# composed route path with their values (`%%` is a literal `%`).
#
# Only a value that is certain is used: a string or a number defined outside
# `when@<env>:` and env-specific files, with no other value anywhere. A path
# with any reference that is not certain (undefined, `%env(...)%`,
# `%kernel.*%`, a value that differs by file or environment, a cycle) is
# returned as written.
module Analyzer::Php::SymfonyParameters
  REFERENCE_RE = /%%|%([^%\s]+)%/
  MAX_DEPTH    = 16

  # Parameters of one app: the directory holding its `config/`.
  class Bag
    getter root : String

    # Every definition of a name: its raw value (nil when it is not a scalar
    # a route can embed) and whether only some environments load it.
    @definitions = {} of String => Array(Tuple(String?, Bool))

    def initialize(@root : String)
    end

    def empty? : Bool
      @definitions.empty?
    end

    def define(name : String, raw : String?, env : Bool) : Nil
      (@definitions[name] ||= [] of Tuple(String?, Bool)) << {raw, env}
    end

    # `text` with each `%name%` replaced and `%%` unescaped, or `text`
    # itself when any reference in it is not certain.
    def resolve(text : String) : String
      return text unless text.includes?('%')
      substitute(text, Set(String).new, 0).try(&.gsub("%%", "%")) || text
    end

    # The container's value of `name` (its references resolved), or nil.
    def value(name : String, visiting : Set(String) = Set(String).new, depth : Int32 = 0) : String?
      return if depth > MAX_DEPTH || visiting.includes?(name)
      definitions = @definitions[name]? || return
      raw = definitions.first[0] || return
      return if definitions.all?(&.[1]) || definitions.any? { |(other, _)| other != raw }
      visiting << name
      resolved = substitute(raw, visiting, depth + 1).try(&.gsub("%%", "%"))
      visiting.delete(name)
      # A `%` left in a value would be read again by the Router; leave it.
      resolved unless resolved.nil? || resolved.includes?('%')
    end

    # `text` with each `%name%` replaced and `%%` kept, or nil when a
    # reference has no certain value.
    private def substitute(text : String, visiting : Set(String), depth : Int32) : String?
      unresolved = false
      replaced = text.gsub(REFERENCE_RE) do |match, m|
        next match unless name = m[1]?
        value(name, visiting, depth) || begin
          unresolved = true
          match
        end
      end
      unresolved ? nil : replaced
    end
  end

  # One bag per app root, from the YAML files `read` returns the content of.
  # Routing files (`config/routes*`, `config/routing*`) are not container
  # configuration.
  def self.collect(files : Enumerable(String), & : String -> String) : Array(Bag)
    bags = {} of String => Bag
    files.each do |path|
      next unless path.ends_with?(".yaml") || path.ends_with?(".yml")
      file = File.expand_path(path)
      next unless index = file.rindex("/config/")
      relative = file[(index + "/config/".size)..]
      next if relative.starts_with?("routes") || relative.starts_with?("routing")
      content = yield path
      next unless content.includes?("parameters")
      root = file[0...index]
      bag = bags[root] ||= Bag.new(root)
      load(bag, content, env_file?(relative))
    end
    bags.values.reject(&.empty?)
  end

  # `text` resolved by the bag of the app `file` belongs to (the longest
  # root it is under), or `text` when it belongs to none.
  def self.resolve(bags : Array(Bag), text : String, file : String) : String
    return text unless text.includes?('%')
    path = File.expand_path(file)
    bag = bags.select { |b| path.starts_with?("#{b.root}/") }.max_by?(&.root.size)
    bag ? bag.resolve(text) : text
  end

  # Files the kernel loads for one environment only: `packages/<env>/*` and
  # `services_<env>.yaml`.
  def self.env_file?(relative : String) : Bool
    relative.matches?(/\Apackages\/[^\/]+\/|\Aservices_[^\/]+\z/)
  end

  # Records the top-level `parameters:` of `content`, and those under
  # `when@<env>:` as env-scoped.
  def self.load(bag : Bag, content : String, env : Bool) : Nil
    document = YAML::Nodes.parse(content).nodes.first?
    return unless document.is_a?(YAML::Nodes::Mapping)
    document.each do |key, node|
      next unless key.is_a?(YAML::Nodes::Scalar)
      if key.value == "parameters"
        define_all(bag, node, env)
      elsif key.value.starts_with?("when@") && node.is_a?(YAML::Nodes::Mapping)
        node.each { |inner, params| define_all(bag, params, true) if inner.is_a?(YAML::Nodes::Scalar) && inner.value == "parameters" }
      end
    end
  rescue YAML::ParseException
  end

  private def self.define_all(bag : Bag, node : YAML::Nodes::Node, env : Bool) : Nil
    return unless node.is_a?(YAML::Nodes::Mapping)
    node.each do |key, value|
      bag.define(key.value, scalar(value), env) if key.is_a?(YAML::Nodes::Scalar)
    end
  end

  # An untagged string, or a plain decimal integer or float as PHP prints it.
  private def self.scalar(node : YAML::Nodes::Node) : String?
    return unless node.is_a?(YAML::Nodes::Scalar) && node.tag.nil?
    case value = YAML::Schema::Core.parse_scalar(node)
    when String
      value
    when Int64
      value.to_s if node.value.matches?(/\A[-+]?(?:0|[1-9]\d*)\z/)
    when Float64
      value.to_s.chomp(".0") if node.value.matches?(/\A[-+]?(?:0|[1-9]\d*)\.\d+\z/) && !value.to_s.includes?('e')
    end
  end
end
