require "yaml"
require "../utils/parser_limit"

# Resolve Symfony route imports once, before the PHP workers read the results.
# All paths come from the scan's file index. Only the caller reads source.
class Noir::SymfonyRouteImports
  # One resource declaration, split by locale because Symfony adds the locale
  # to the route name. An absent methods option inherits the inner methods,
  # whereas an explicit empty list resets them to ANY.
  record Import, path : String, prefix : String = "", locale : String? = nil,
    name_prefix : String = "", methods : Array(String)? = nil,
    trailing_slash_on_root : Bool = true, excludes : Array(String) = [] of String do
    def covers?(file : String) : Bool
      return false unless file == path || file.starts_with?("#{path}/")
      return true if excludes.empty?
      candidate = file
      while candidate.size >= path.size
        return false if excludes.any? { |glob| File.match?(glob, candidate) rescue false }
        parent = File.dirname(candidate)
        break if parent == candidate
        candidate = parent
      end
      true
    end
  end

  # Keep the outermost import first. Symfony applies path prefixes inside out,
  # but the outermost explicit methods option overrides everything below it.
  record Mount, chain : Array(Import) = [] of Import, environment : String? = nil do
    def methods_for(declared : Array(String)) : Array(String)
      methods = chain.each.compact_map(&.methods).first? || declared
      methods.empty? ? ["ANY"] : methods
    end

    def name_scope : Tuple(String, String?)
      {chain.join(&.name_prefix), chain.each.compact_map(&.locale).first?}
    end
  end

  @controllers = [] of Mount
  @routing_files = {} of String => Array(Mount)

  def self.route_file?(path : String) : Bool
    yaml?(path) && path.includes?("config") && (path.includes?("routes") || path.includes?("routing"))
  end

  def self.yaml?(path : String) : Bool
    path.ends_with?(".yaml") || path.ends_with?(".yml")
  end

  def self.methods(node : YAML::Any?) : Array(String)?
    return if node.nil? || node.raw.nil?
    values = node.as_a?.try(&.compact_map(&.as_s?)) || [node.as_s?].compact
    values.reject(&.empty?).map(&.upcase).uniq!
  end

  def routing_file?(path : String) : Bool
    SymfonyRouteImports.route_file?(path) || @routing_files.has_key?(File.expand_path(path))
  end

  def mounts_for(path : String) : Array(Mount)
    file = File.expand_path(path)
    mounts = @routing_files[file]? || @controllers.select(&.chain.last.covers?(file))
    return [Mount.new] if mounts.empty?

    # Environment directories are alternatives. A later shared import
    # replaces the same route in every environment, just as the kernel does.
    mounts.group_by(&.name_scope).values.flat_map do |group|
      if group.last.environment.nil?
        [group.last]
      else
        group.group_by(&.environment).values.map(&.last)
      end
    end
  end

  # Parse each registered YAML file at most once, including explicitly
  # imported files outside config/routes*. Helpers are not extra entry points.
  def collect(files : Array(String), & : String -> String) : Nil
    sources = files.to_h { |path| {File.expand_path(path), path} }
    pending = sources.keys.select { |path| SymfonyRouteImports.route_file?(path) }
    declarations = {} of String => Array(Import)
    referenced = Set(String).new
    while source = pending.pop?
      next if declarations.has_key?(source)
      imports = parse(source, yield sources[source])
      declarations[source] = imports
      imports.each do |entry|
        next unless sources.has_key?(entry.path)
        pending << entry.path if referenced.add?(entry.path)
      end
    end

    roots = declarations.keys.reject { |file| referenced.includes?(file) && load_order(file) == 3 }
    roots.sort_by! { |file| {load_order(file), file} }
    roots.each do |root|
      env = load_order(root) == 0 ? File.basename(File.dirname(root)) : nil
      expand(root, Mount.new(environment: env), declarations)
    end
  end

  private def load_order(file : String) : Int32
    case file
    when %r{/config/routes/[^/]+/[^/]+\.ya?ml\z} then 0
    when %r{/config/routes/[^/]+\.ya?ml\z}       then 1
    when %r{/config/routes\.ya?ml\z}             then 2
    else                                              3
    end
  end

  # Depth-first expansion at the declaration site preserves YAML order.
  # A file can be imported more than once, but never along its own ancestry.
  private def expand(root : String, initial : Mount, declarations : Hash(String, Array(Import))) : Nil
    # When two imports give an entire YAML resource the same names, only
    # the later one can survive. Visit it first to avoid expanding the same
    # subtree repeatedly, then restore declaration order for precedence.
    seen = Set(Tuple(String, Tuple(String, String?))).new
    controllers = [] of Mount
    stack = [{root, initial}]
    while item = stack.pop?
      file, mount = item
      unless children = declarations[file]?
        controllers << mount
        next
      end

      next unless seen.add?({file, mount.name_scope})
      (@routing_files[file] ||= [] of Mount) << mount
      children.each do |child|
        if declarations.has_key?(child.path)
          next unless ParserLimit.allow_depth?(mount.chain.size)
          next if child.path == root || mount.chain.any? { |step| step.path == child.path }
        end
        next if child.locale && mount.chain.any? { |step| step.locale && step.locale != child.locale }
        stack << {child.path, Mount.new(mount.chain + [child], mount.environment)}
      end
    end
    @controllers.concat(controllers.reverse!)
  end

  private def parse(file : String, content : String) : Array(Import)
    imports = [] of Import
    dir = File.dirname(file)
    routes = YAML.parse(content).as_h? || return imports
    routes.each_value do |route|
      entry = route.as_h? || next
      node = entry[YAML::Any.new("resource")]? || next
      resource = node.as_s? || node.as_h?.try(&.[YAML::Any.new("path")]?.try(&.as_s?))
      next if resource.nil? || resource.starts_with?('@') || resource.matches?(/\.xml\z/i)
      next if entry[YAML::Any.new("type")]?.try(&.as_s?) == "service"

      target = File.expand_path(resource, dir).rstrip('/')
      name = entry[YAML::Any.new("name_prefix")]?.try(&.as_s?) || ""
      methods = SymfonyRouteImports.methods(entry[YAML::Any.new("methods")]?)
      trailing = entry[YAML::Any.new("trailing_slash_on_root")]?.try(&.as_bool?) != false
      exclude = entry[YAML::Any.new("exclude")]?
      excludes = (exclude.try(&.as_a?).try(&.compact_map(&.as_s?)) || [exclude.try(&.as_s?)].compact)
        .map { |glob| File.expand_path(glob, dir).rstrip('/') }
      prefix = entry[YAML::Any.new("prefix")]?
      if localized = prefix.try(&.as_h?)
        localized.each do |locale, value|
          next unless text = value.as_s?
          imports << Import.new(target, text, locale.as_s?, name, methods, trailing, excludes)
        end
      else
        imports << Import.new(target, prefix.try(&.as_s?) || "", nil, name, methods, trailing, excludes)
      end
    end
    imports
  rescue YAML::ParseException
    # The analyzer reports malformed YAML at its original file and line.
    [] of Import
  end
end
