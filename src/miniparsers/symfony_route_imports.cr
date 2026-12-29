require "yaml"
require "../utils/parser_limit"
require "../utils/spec_line_index"
require "./symfony_php_routes"
require "./symfony_route_names"

# What an app's routing files declare, whatever format they are written in,
# and where their imports mount it. Resolved once, before the PHP workers
# read the results. All paths come from the scan's file index. Only the
# caller reads source.
class Noir::SymfonyRouteImports
  # SecurityBundle's loader: a route at each firewall's logout path.
  LOGOUT_LOADER = "security.route_loader.logout"

  # A class that loads routing itself without being named *Kernel.
  CUSTOM_KERNEL_RE = /\bfunction\s+configureRoutes\s*\(\s*(?:[\w\\]*(?:RoutingConfigurator|RouteCollectionBuilder)\b|\$\w+\s*\))/

  # `{_locale?en}`, a default that a route's own `locale` overrides.
  INLINE_LOCALE_RE = /\{!?_locale(?:<[^>]*>)?\?([^}]*)\}/

  # A locale that is not literal. No localized prefix serves it.
  UNKNOWN_LOCALE = "\0"

  # The types a PHP file's import is followed for. Others are custom loaders.
  TYPES = {nil, "attribute", "annotation", "php", "yaml", "directory"}

  # No file system has a longer path, so a longer resource is not one.
  MAX_PATH = 4096

  private alias Php = SymfonyPhpRoutes
  private alias Names = SymfonyRouteNames

  # One resource declaration, split by locale because Symfony adds the locale
  # to the route name. An absent methods option inherits the inner methods,
  # whereas an explicit empty list resets them to ANY. One that `relocates`
  # sets the locale of its routes, which an outer localized prefix goes by.
  record Import, path : String, prefix : String = "", locale : String? = nil,
    name_prefix : String = "", methods : Array(String)? = nil,
    trailing_slash_on_root : Bool = true, excludes : Array(String) = [] of String,
    type : String? = nil, line : Int32? = nil, environment : String? = nil,
    group : UInt64 = 0_u64, relocates : Bool = false do
    # A `.php` resource is a routing file unless its type says controller.
    def routing? : Bool
      !path.ends_with?(".php") || type.nil? || type == "php"
    end

    def reaches?(file : String) : Bool
      file == path || file.starts_with?("#{path}/")
    end

    def covers?(file : String) : Bool
      return false unless reaches?(file)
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

  # A route declared in a routing file: one path, or one per locale, which
  # its name then ends with (`localized`), or the locale it sets. A route that is not `certain` only
  # says that its name may be taken.
  record Route, name : String?, paths : Array(Tuple(String?, String)), methods : Array(String),
    controller : String?, line : Int32?, environment : String? = nil, localized : Bool = false,
    certain : Bool = true, group : UInt64 = 0_u64

  alias Declaration = Import | Route

  # Keep the outermost import first. Symfony applies path prefixes inside out,
  # but the outermost explicit methods option overrides everything below it.
  # `php` tells that PHP configuration takes part, `certain` that the kernel
  # loads the root file.
  record Mount, chain : Array(Import) = [] of Import, environment : String? = nil, app : String? = nil,
    php : Bool = false, certain : Bool = true, order : Names::Order = Names::Order.new do
    def methods_for(declared : Array(String)) : Array(String)
      methods = chain.each.compact_map(&.methods).first? || declared
      methods.empty? ? ["ANY"] : methods
    end

    def name_scope : Tuple(String, String?)
      {chain.join(&.name_prefix), locale}
    end

    def locale : String?
      chain.each.compact_map(&.locale).first?
    end

    # A localized prefix mounts only the routes of its own locale, and those
    # that have none.
    def serves?(route_locale : String?) : Bool
      mounted = locale
      mounted.nil? || route_locale.nil? || mounted == route_locale
    end
  end

  # The files an import that cannot be followed may load: one that is
  # conditional, or whose resource, prefix or type is not readable. `named`
  # tells that the source spells a part of their path, `routing` that they can
  # be routing files, `php` that the resource says so.
  private record Unfollowed, source : String, files : Regex, own : String? = nil, named : Bool = true,
    routing : Bool = true, controllers : Bool = true, php : Bool = false do
    def loads?(file : String) : Bool
      return false if file == source || own.try { |dir| file.starts_with?(dir) }
      files.matches?(file)
    end
  end

  @controllers = [] of Mount
  @routing_files = {} of String => Array(Mount)
  @declarations = {} of String => Array(Declaration)
  # Apps with an import that could load any controller.
  @unresolved = Set(String).new
  @unfollowed = [] of Unfollowed
  # Files a Kernel loads itself instead of the default ones.
  @kernel_loaded = Set(String).new
  # Each Kernel, and whether it loads config/routes* the default way first.
  @kernels = {} of String => Bool
  @micro_kernels = Set(String).new
  # Those that load no PHP file below config/routes/.
  @main_only_kernels = Set(String).new
  # The directories that hold a bundle's class.
  @bundles = Set(String).new
  @sources = {} of String => String
  # The directories that hold a config/routes*, deepest first.
  @apps = [] of String
  @default_loading = {} of String => Bool
  @names = Names.new
  # Whether any PHP configuration is mounted. Without it no name is compared.
  getter? php = false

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

  # Where the routes a routing file declares are mounted, or a controller's.
  def mounts_for(path : String) : Array(Mount)
    file = File.expand_path(path)
    return controller_mounts_for(path) unless mounts = @routing_files[file]?
    effective(mounts) || without_php(mounts) || (SymfonyRouteImports.route_file?(file) ? [Mount.new] : [] of Mount)
  end

  # Where a controller's attribute routes are mounted: nowhere when every
  # import that reaches it excludes it, at its bare path when none does. One
  # that an unfollowed import may load as well keeps what YAML says of it, and
  # so does one asked for without `php`.
  def controller_mounts_for(path : String, php : Bool = true) : Array(Mount)
    file = File.expand_path(path)
    reached = @controllers.select(&.chain.last.reaches?(file))
    mounts = reached.select(&.chain.last.covers?(file))
    open = !reached.empty? && @unfollowed.any? { |import| import.controllers && import.loads?(file) }
    unless mounts.empty?
      known = effective(mounts) if php
      return known || without_php(mounts) || [Mount.new]
    end
    excluded = !reached.empty? && !open && !kernel?(file) && @unresolved.none? { |root| file.starts_with?(root) }
    excluded ? [] of Mount : [Mount.new]
  end

  # Environment directories are alternatives. A later shared import
  # replaces the same route in every environment, just as the kernel does.
  # Nil when PHP configuration leaves open which import is the later one.
  private def effective(mounts : Array(Mount)) : Array(Mount)?
    mounts.group_by(&.name_scope).values.flat_map do |group|
      last = group.last
      return if group[0...-1].any? { |mount| (mount.php || last.php) && !Names.before?(mount.order, last.order) }
      last.environment.nil? ? [last] : group.group_by(&.environment).values.map(&.last)
    end
  end

  private def without_php(mounts : Array(Mount)) : Array(Mount)?
    mounts = mounts.reject(&.php)
    effective(mounts) unless mounts.empty?
  end

  # A configured route's name under `mount`, `index` being its place in the
  # file's declarations. Nil without a name.
  def config_claim(path : String, mount : Mount, route : Route, locale : String?, index : Int32) : Names::Claim?
    name = route.name || return
    order = mount.order.empty? ? mount.order : mount.order + [Names::Step.new(index, route.group)]
    claim(path, mount, name, locale, route.localized, mount.environment || route.environment).copy_with(
      order: order, php: mount.php || php?(path), declared: php?(path), certain: route.certain && mount.certain && !order.empty?)
  end

  # Takes an attribute route's name under `mount`.
  def attribute_claim(path : String, mount : Mount, name : String, locale : String?, localized : Bool, environment : String?) : Names::Claim
    claim(path, mount, name, locale, localized, mount.environment || environment).tap { |own| @names.add(own) }
  end

  # The same for one whose path, or the locale it sets, is not readable.
  def attribute_claim(path : String, mount : Mount, name : String) : Nil
    claim_any_locale(claim(path, mount, name, UNKNOWN_LOCALE, false, mount.environment))
  end

  private def claim_any_locale(own : Names::Claim) : Nil
    @names.add(own.copy_with(certain: false))
    @names.add(own.copy_with(name: "#{own.name}.\0", of_locale: true))
  end

  # Whether another route takes the name. Attribute routes count once each
  # has its `attribute_claim`.
  def replaced?(claim : Names::Claim) : Bool
    @names.replaced?(claim)
  end

  private def claim(path : String, mount : Mount, name : String, locale : String?, localized : Bool, environment : String?) : Names::Claim
    suffix = locale ? (locale if localized) : mount.locale
    full = "#{mount.name_scope[0]}#{name}#{suffix ? ".#{suffix}" : ""}"
    Names::Claim.new(mount.app || app_of(File.expand_path(path)), full, mount.order, environment,
      php: mount.php, certain: mount.certain && !mount.order.empty?, localized: !suffix.nil?)
  end

  # The declarations of a routing file, in order. One `collect` did not read
  # is decoded here, so that a malformed file raises to the caller.
  def declarations(path : String, & : String -> String) : Array(Declaration)
    file = File.expand_path(path)
    @declarations[file]? || decode(file, yield path) || [] of Declaration
  end

  # Decode each routing file at most once, including explicitly imported
  # files outside config/routes*. Helpers are not extra entry points.
  def collect(files : Array(String), & : String -> String) : Nil
    @sources = files.to_h { |path| {File.expand_path(path), path} }
    @apps = @sources.keys.select { |file| load_order(file) < 3 }.map { |file| app_root(file) }.uniq!.sort_by! { |root| -root.size }
    @bundles = @sources.keys.select(&.ends_with?("Bundle.php")).map { |file| "#{File.dirname(file)}/" }.to_set
    pending = @sources.keys.select { |path| SymfonyRouteImports.route_file?(path) || (php?(path) && load_order(path) != 3) }
    referenced = Set(String).new
    in_yaml = Set(String).new
    visited = Set(String).new
    while source = pending.pop?
      next unless visited.add?(source)
      known = @unfollowed.size
      declared = begin
        decode(source, yield @sources[source])
      rescue YAML::ParseException
        # The analyzer reports malformed YAML at its original file and line.
        @routing_files[source] = [Mount.new]
        nil
      end
      @unfollowed.each(within: known..) { |import| pending.concat(@sources.keys.select { |file| php?(file) && import.loads?(file) }) if import.php && import.routing }
      unless declared
        unresolved(source) unless kernel?(source)
        next
      end
      @declarations[source] = declared
      declared.each do |entry|
        next unless entry.is_a?(Import) && entry.routing? && @sources.has_key?(entry.path)
        in_yaml << entry.path unless php?(source)
        pending << entry.path if referenced.add?(entry.path)
      end
    end

    if @declarations.each_key.any? { |file| php?(file) && load_order(file) < 3 }
      @sources.each do |file, path|
        @kernels[file] = false if php?(file) && !kernel?(file) && (yield path).matches?(CUSTOM_KERNEL_RE)
      end
    end
    shadowed = follow_unfollowed
    mount_roots(referenced, in_yaml, shadowed)
    @php = @routing_files.each_key.any? { |file| php?(file) }
    claim_names if @php
  end

  # What a file that may be loaded another way imports may be as well.
  # Returns the routing files concerned.
  private def follow_unfollowed : Set(String)
    concerned = Set(String).new
    paths = Set(String).new
    pending = @unfollowed.select { |import| import.named && import.routing }
    while import = pending.pop?
      @declarations.each do |file, declared|
        next unless import.loads?(file) && concerned.add?(file)
        declared.each do |entry|
          next unless entry.is_a?(Import) && entry.path != LOGOUT_LOADER && paths.add?(entry.path)
          nested = Unfollowed.new(file, /\A#{Regex.escape(entry.path)}(?:\/|\z)/)
          pending << nested
          @unfollowed << nested
        end
      end
    end
    concerned
  end

  private def mount_roots(referenced : Set(String), in_yaml : Set(String), shadowed : Set(String)) : Nil
    roots = @declarations.keys.select { |file| !@kernel_loaded.includes?(file) && root?(file, referenced) }
    roots.sort_by! { |file| {load_order(file), file} }
    # Symfony 7.4 sorts a directory's files naturally, earlier versions by byte.
    natural = roots.sort_by { |file| {load_order(file), file.gsub(/\d+/, &.rjust(20, '0'))} }.each_with_index.to_h
    roots.each_with_index do |root, index|
      env = load_order(root) == 0 ? File.basename(File.dirname(root)) : nil
      # Nothing tells when a Kernel of its own loads the default files, if at all.
      group = kernel?(root) && !@kernels[root]? ? 1_u64 : 0_u64
      expand(root, Mount.new(environment: env, app: app_of(root), certain: loaded?(root),
        order: [Names::Step.new(index, group, natural[root])]), shadowed)
    end
    # A YAML file that only an unfollowed PHP one imports is still read.
    @declarations.each_key do |file|
      next if php?(file) || @routing_files.has_key?(file) || in_yaml.includes?(file) || !SymfonyRouteImports.route_file?(file)
      expand(file, Mount.new(app: app_of(file), certain: false), shadowed)
    end
    @declarations.each do |file, declared|
      next if @routing_files.has_key?(file) || replaced_by_yaml?(file)
      unresolved(file) if declared.any?(Import)
    end
  end

  private def claim_names : Nil
    @declarations.each do |file, declared|
      mounts = if !php?(file) || @routing_files.has_key?(file)
                 mounts_for(file)
               elsif replaced_by_yaml?(file) || load_order(file) == 0
                 [] of Mount
               else
                 [Mount.new] # It may be loaded, nobody knows where.
               end
      declared.each_with_index do |route, index|
        next unless route.is_a?(Route)
        locales = route.paths.empty? ? [nil] : route.paths.map(&.[0])
        locales.each do |locale|
          mounts.each do |mount|
            next unless mount.serves?(locale) || locale == UNKNOWN_LOCALE
            own = config_claim(file, mount, route, locale, index) || next
            # A path that is not readable may be one per locale, and a prefix
            # adds its locale only to a route that sets none.
            open = locale == UNKNOWN_LOCALE ? mount.locale : route.paths.empty? && mount.locale.nil?
            open ? claim_any_locale(own) : @names.add(own)
          end
        end
      end
    end
  end

  # Whether the file is read without another one importing it. A PHP file has
  # to be one the kernel certainly loads, and loads nowhere else.
  private def root?(file : String, referenced : Set(String)) : Bool
    return load_order(file) != 3 || !referenced.includes?(file) unless php?(file)
    return true if kernel?(file)
    loaded?(file) && @unfollowed.none? do |import|
      import.routing && import.loads?(file) && (import.named || file.starts_with?(app_of(import.source)))
    end
  end

  # Whether the kernel certainly loads the file by itself: config/routes/ and
  # the directory in it for prod, and config/routes.php only when there is no
  # config/routes.yaml.
  private def loaded?(file : String) : Bool
    return true if kernel?(file)
    default = case load_order(file)
              when 0 then File.basename(File.dirname(file)) == "prod"
              when 1 then true
              when 2 then !replaced_by_yaml?(file) && !file.ends_with?(".yml")
              else        false
              end
    root = app_root(file)
    return false if php?(file) && load_order(file) < 2 && @main_only_kernels.any? { |kernel| app_of(kernel) == root }
    default && @default_loading.put_if_absent(root) { default_loading?(root) }
  end

  # A kernel loads the config directory of its own app only. A bundle's, or
  # one in another app's tree, needs a kernel of its own, not of its tests.
  private def default_loading?(root : String) : Bool
    own = @kernels.select { |file, _| app_of(file) == root }
    return false unless own.values.all?
    return true if own.each_key.any? { |file| @micro_kernels.includes?(file) && !file[root.size..].matches?(/(?:\A|\/)tests?\//i) }
    !root.ends_with?("/Resources/") && @apps.none? { |app| app != root && root.starts_with?(app) } &&
      @kernels.each_key.none? { |file| app_of(file) != root && root.starts_with?(app_root(file)) } &&
      !@bundles.includes?(root) && !@bundles.includes?("#{root}src/")
  end

  private def replaced_by_yaml?(file : String) : Bool
    php?(file) && load_order(file) == 2 && @sources.has_key?("#{file.rchop("php")}yaml")
  end

  private def load_order(file : String) : Int32
    case file
    when %r{/config/routes/[^/]+/[^/]+\.(?:ya?ml|php)\z} then 0
    when %r{/config/routes/[^/]+\.(?:ya?ml|php)\z}       then 1
    when %r{/config/routes\.(?:ya?ml|php)\z}             then 2
    when %r{Kernel\.php\z}                               then 4
    else                                                      3
    end
  end

  private def php?(file : String) : Bool
    file.ends_with?(".php")
  end

  private def kernel?(file : String) : Bool
    file.ends_with?("Kernel.php")
  end

  private def unresolved(file : String) : Nil
    @unresolved << app_root(file)
  end

  # The directory, slash included, that holds the file's config/ or src/.
  private def app_root(file : String) : String
    index = file.rindex("/config/") || file.rindex("/src/")
    index ? file[0..index] : "#{File.dirname(file)}/"
  end

  # The app a file belongs to: the closest one above it with a config/routes*.
  private def app_of(file : String) : String
    @apps.find { |root| file.starts_with?(root) } || app_root(file)
  end

  # Depth-first expansion at the declaration site preserves import order.
  # A file can be imported more than once, but never along its own ancestry.
  # A PHP file has a mount only when the way to it is certain.
  private def expand(root : String, initial : Mount, shadowed : Set(String)) : Nil
    # When two imports give an entire resource the same names, only the
    # later one can survive. Visit it first to avoid expanding the same
    # subtree repeatedly, then restore declaration order for precedence.
    seen = Set(Tuple(String, Tuple(String, String?), String?)).new
    controllers = [] of Mount
    routing = [] of Tuple(String, Mount)
    stack = [{root, initial}]
    while item = stack.pop?
      file, mount = item
      importer = mount.chain.last?
      children = importer.nil? || importer.routing? ? @declarations[file]? : nil
      unless children
        controllers << mount
        next
      end

      php = php?(file)
      next if php && !kernel?(file) && (!mount.certain || shadowed.includes?(file))
      next unless seen.add?({file, mount.name_scope, mount.environment})
      mount = mount.copy_with(php: true) if php
      routing << {file, mount}
      children.each_with_index do |child, index|
        next unless child.is_a?(Import) && child.path != LOGOUT_LOADER
        if child.routing? && @declarations.has_key?(child.path)
          next unless ParserLimit.allow_depth?(mount.chain.size)
          next if child.path == root || mount.chain.any? { |step| step.path == child.path }
        end
        next if child.locale && mount.chain.any? { |step| step.locale && step.locale != child.locale }
        next if child.relocates && mount.php && mount.locale
        stack << {child.path, mount.copy_with(chain: mount.chain + [child], environment: mount.environment || child.environment,
          order: mount.order.empty? ? mount.order : mount.order + [Names::Step.new(index, child.group)])}
      end
    end
    @controllers.concat(controllers.reverse!)
    routing.reverse_each { |source, step| (@routing_files[source] ||= [] of Mount) << step }
  end

  # Nil for a PHP file that is not routing configuration.
  private def decode(file : String, content : String) : Array(Declaration)?
    return declare(file, yaml_entries(content)) unless php?(file)
    @kernels[file] = true if kernel?(file)
    @micro_kernels << file if kernel?(file) && content.includes?("MicroKernelTrait")
    return unless content.matches?(kernel?(file) ? /configureRoutes|getConfigDir/ : /\breturn\b/i)
    php = Php.new(content, file)
    entries = php.entries
    if kernel?(file)
      @kernels[file] = php.loads_defaults?
      @main_only_kernels << file if php.loads_main_only?
    end
    declared = declare(file, entries || return)
    @kernel_loaded.concat(declared.compact_map { |entry| entry.path if entry.is_a?(Import) && entry.path != file }) if php.replaces_defaults?
    declared
  end

  private def yaml_entries(content : String) : Array(Php::Entry)
    entries = [] of Php::Entry
    routes = YAML.parse(content).as_h? || return entries
    # A route is declared by its name key, so that key's line is where a
    # reviewer has to look.
    lines = SpecLineIndex.yaml(content, max_depth: content.includes?("when@") ? 2 : 1)
    routes.each do |key, value|
      name = key.as_s?
      if name && name.starts_with?("when@")
        value.as_h?.try &.each do |inner, entry|
          line = inner.as_s?.try { |text| lines.line(name, text) }
          entries << Php::Entry.new(inner.as_s?, entry, line, name.lchop("when@"))
        end
      else
        entries << Php::Entry.new(name, value, name.try { |text| lines.line(text) })
      end
    end
    entries
  end

  # YamlFileLoader::loadContent, for every format. A `when@prod` entry is an
  # alternative to a shared one; other environments' blocks are not read.
  private def declare(file : String, entries : Array(Php::Entry)) : Array(Declaration)
    declared = [] of Declaration
    entries.each do |item|
      active = item.environment.nil? || item.environment == "prod"
      unless entry = item.value.as_h?
        next unless item.value == Php::UNREADABLE
        active ? unfollowed(file, "\0") : unresolved(file)
        declared << Route.new(item.name, [] of Tuple(String?, String), [] of String, nil, item.line, item.environment, certain: false) if active
        next
      end
      if field(entry, "resource")
        if active
          declared.concat(imports_of(file, entry, item))
        elsif !configuration?(resource_of(entry) || "\0")
          unresolved(file)
        end
      elsif active && (route = route_of(entry, item))
        declared << route
      end
    end
    declared
  end

  private def field(entry : Php::Fields, key : String) : YAML::Any?
    entry[YAML::Any.new(key)]?.try { |value| value unless value.raw.nil? }
  end

  private def route_of(entry : Php::Fields, item : Php::Entry) : Route?
    defaults = field(entry, "defaults")
    path = field(entry, "path")
    locale = locale_of(entry)
    methods = field(entry, "methods")
    paths = if text = path.try(&.as_s?)
              [{locale || text[INLINE_LOCALE_RE, 1]?.presence, text.presence || "/"}]
            else
              path.try(&.as_h?).try(&.compact_map { |key, value| value.as_s?.try { |own| {key.as_s?, own.presence || "/"} } })
            end
    # A localized route that sets one locale for all its paths is not read.
    unless paths && item.certain && {path, methods}.all? { |value| Php.readable?(value) } && (text || locale.nil?)
      # An alias takes the name too.
      return Route.new(item.name, [] of Tuple(String?, String), [] of String, nil, item.line, item.environment, certain: false, group: item.group)
    end
    controller = field(entry, "controller") || defaults.try(&.as_h?).try { |own| field(own, "_controller") }
    action = controller.try { |ref| ref.as_s? || ref.as_a?.try(&.map { |part| part.as_s? || "\0" }.join("::")) }
    Route.new(item.name, paths, SymfonyRouteImports.methods(methods) || [] of String, action, item.line, item.environment,
      localized: text.nil?, group: item.group)
  end

  # The `_locale` default an entry gives its routes.
  private def locale_of(entry : Php::Fields) : String?
    defaults = field(entry, "defaults")
    return UNKNOWN_LOCALE if defaults == Php::UNREADABLE
    locale = field(entry, "locale") || defaults.try(&.as_h?).try { |own| field(own, "_locale") }
    Php.readable?(locale) ? locale.try(&.as_s?) : UNKNOWN_LOCALE
  end

  private def resource_of(entry : Php::Fields) : String?
    node = field(entry, "resource")
    path = node.try(&.as_s?) || node.try(&.as_h?).try { |psr4| field(psr4, "path").try(&.as_s?) }
    path && path.size > MAX_PATH ? "\0" : path
  end

  # `File.extname` refuses a NUL.
  private def extension(resource : String) : String
    resource[/\.[^.\/]*\z/]? || ""
  end

  # Whether a resource can only be other routing files.
  private def configuration?(resource : String) : Bool
    suffix = extension(resource)
    suffix.matches?(/\A\.(?:ya?ml|\{.*ya?ml.*\})\z/) || (resource.starts_with?('@') && !suffix.empty?)
  end

  private def imports_of(file : String, entry : Php::Fields, item : Php::Entry) : Array(Import)
    imports = [] of Import
    dir = File.dirname(file)
    node = field(entry, "resource")
    resource = resource_of(entry) || return imports
    options = {"prefix", "name_prefix", "methods", "trailing_slash_on_root", "exclude", "type"}.map { |key| field(entry, key) }
    prefix, name_prefix, method_list, slash, exclude, type = options
    type = type.try(&.as_s?)
    logout = resource == LOGOUT_LOADER
    # Symfony applies `exclude` by globbing, which its directory loader fails on.
    followed = item.certain && !resource.includes?('\0') && Php.readable?(node) && options.all? { |option| Php.readable?(option) } &&
               !resource.matches?(/\A@|[*?{\[]|\Arouting\.controllers\z|\.xml\z/i) && !(type == "directory" && exclude) &&
               (logout || !php?(file) || TYPES.includes?(type))
    unless followed
      unfollowed(file, resource, type)
      return imports
    end
    return imports if type == "service" && !logout

    targets = [logout ? resource : File.expand_path(resource, dir).rstrip('/')]
    if type == "directory"
      targets = routing_files_in(targets.first)
      type = nil
    end
    excludes = (exclude.try(&.as_a?).try(&.compact_map(&.as_s?)) || [exclude.try(&.as_s?)].compact)
      .map { |glob| File.expand_path(glob, dir).rstrip('/') }
    relocates = !locale_of(entry).nil? || prefix.try(&.as_s?).try(&.matches?(INLINE_LOCALE_RE)) == true
    prefixes = prefix.try(&.as_h?).try(&.compact_map { |locale, value| value.as_s?.try { |text| {locale.as_s?, text} } })
    targets.each do |target|
      (prefixes || [{nil, prefix.try(&.as_s?) || ""}]).each do |locale, text|
        imports << Import.new(target, text, locale, name_prefix.try(&.as_s?) || "", SymfonyRouteImports.methods(method_list),
          slash.try(&.as_bool?) != false, excludes, type, item.line, item.environment, item.group, relocates)
      end
    end
    imports
  end

  # What DirectoryLoader loads, in scandir()'s order.
  private def routing_files_in(dir : String) : Array(String)
    files = @sources.keys.select { |file| file.starts_with?("#{dir}/") && !file[dir.size..].includes?("/.") }
    files.sort_by!(&.split('/'))
  end

  # Records what an import that is not followed may load. A NUL stands for an
  # unknown part of `resource`.
  private def unfollowed(file : String, resource : String, type : String? = nil) : Nil
    bundled = resource.starts_with?('@')
    suffix = extension(resource)
    configuration = configuration?(resource)
    # A bundle's file cannot be in the config directory of the importing app.
    own = "#{app_root(file)}config/" if bundled
    known = bundled ? "/**/#{resource.partition('/').last}" : located(resource, File.dirname(file))
    # What a file of the scan loads in turn is known, `follow_unfollowed` adds it.
    unresolved(file) unless configuration || (suffix == ".php" && @sources.has_key?(known))
    named = resource.rchop(suffix).matches?(/\w/)
    @unfollowed << Unfollowed.new(file, matcher(known.rstrip('/')), own, named,
      routing: type.nil? || type.matches?(/\0|\A(?:php|yaml|glob|directory)\z/),
      controllers: named && !configuration && resource.includes?('/'), php: suffix.includes?("php"))
  end

  # The path a resource is at. What comes before the last `../` that follows
  # an unknown part is unknown as well.
  private def located(resource : String, dir : String) : String
    head, unknown, tail = resource.partition('\0')
    tail = tail.rpartition("../").last
    unless head.empty?
      slash = head.ends_with?('/') && !unknown.empty? ? "/" : ""
      head = "#{File.expand_path(head, dir).rstrip('/')}#{slash}"
    end
    "#{head}#{unknown}#{tail}"
  end

  # A glob, NULs included, for a path and everything below it.
  private def matcher(glob : String) : Regex
    # A pattern this open could take the regex engine too long.
    return Regex.new(".") if glob.count("\0*{") > 8
    depth = 0
    source = glob.gsub(/\/\*\*\/|\*+|\[[^\]\/]*\]|[^\w\/]/) do |token|
      case token
      when "/**/"          then "/(?:.*/)?"
      when "\0", /\A\*\*/  then ".*"
      when "*"             then "[^/]*"
      when "?", /\A\[.*\]/ then "[^/]"
      when "{"             then "(?:".tap { depth += 1 }
      when "}"             then depth > 0 ? ")".tap { depth -= 1 } : "\\}"
      when ","             then depth > 0 ? "|" : ","
      else                      Regex.escape(token)
      end
    end
    Regex.new("\\A#{source}#{")" * depth}(?:/|\\z)")
  end
end
