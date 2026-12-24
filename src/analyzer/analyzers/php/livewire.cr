require "../../engines/php_engine"
require "json"
require "../../../miniparsers/php_class_members"

module Analyzer::Php
  # Livewire components are reached through one endpoint, `POST
  # /livewire/update` (v3; v2 posts to `/livewire/message/<name>`), whose JSON payload names the component, the
  # property `updates` and the method `calls`. Every public method that is
  # not a lifecycle hook is a callable action and every public property is
  # client-writable unless `#[Locked]` / `#[Reactive]`.
  #
  # One endpoint per action, disambiguated by a URL fragment
  # (`/livewire/update#edit-post.save`) the way OpenRPC and GraphQL do it —
  # the optimizer dedupes on `(method, url)`, so without the fragment every
  # component would collapse into one endpoint. A component with no actions
  # still gets `#<component>` for its writable properties.
  #
  # Components: classes extending `Livewire\Component` (named from their
  # namespace below `…\Livewire\`, kebab-cased: `App\Livewire\Posts\EditPost`
  # → `posts.edit-post`) and class-based Volt single-file components
  # (`new class extends Component` in a Blade view, named from the view path).
  class Livewire < PhpEngine
    analyzer_for "php_livewire"

    DEFAULT_UPDATE_PATH = "/livewire/update"
    # Livewire 2 posts each component to its own `/livewire/message/<name>`.
    V2_MESSAGE_PATH = "/livewire/message/"
    # A `require` constraint naming major 2 and no later one (`^2.12`, not
    # `^2.0 || ^3.0`).
    V2_MAJOR    = /(?<![\d.])2\./
    LATER_MAJOR = /(?<![\d.])(?:[3-9]|\d\d)\./

    IMPORT_RE    = /Livewire\\(?:Volt\\)?Component\b/
    CLASS_RE     = /(?<!::)\b(abstract\s+)?(?:(?:final|readonly)\s+)*class\s+([A-Za-z_]\w*)\s+extends\s+\\?(?:Livewire\\(?:Volt\\)?)?Component\b[^{;]*\{/
    VOLT_RE      = /\bnew\s+class\b[^{;]*?\bextends\s+\\?(?:Livewire\\(?:Volt\\)?)?Component\b[^{;]*\{/
    NAMESPACE_RE = /\bnamespace\s+([\w\\]+)\s*;/
    # Names Livewire refuses to call from the client: lifecycle hooks, their
    # per-trait variants (`mountWithTabs`) and the hydrate/update wildcards.
    LIFECYCLE_RE = /\A(?:render|placeholder|exception|rendering|rendered|(?:mount|boot|booted)(?:[A-Z]\w*)?|(?:hydrate|dehydrate|updating|updated)\w*|__\w+)\z/
    LOCKED_RE    = /#\[[^\]]*\b(?:Locked|Reactive)\b/
    COMPUTED_RE  = /#\[[^\]]*\bComputed\b/
    VIEW_DIRS    = ["views/livewire/", "views/"]

    # `setUpdateRoute` path per app (`composer_project_root`), so one app's
    # custom route does not move a sibling app's components.
    @update_paths = {} of String => String
    @update_path_lock = Mutex.new
    @v2_roots = {} of String => Bool
    # Project classes extending `Component` by fully qualified name, with
    # their writable props and actions, so `class UsersTable extends
    # BaseTable` is a component that inherits them.
    # Only direct base classes are followed.
    alias Members = Tuple(Array(Param), Array(Noir::PhpClassMembers::Member))
    @bases = {} of String => Members
    @subclass_re : Regex? = nil

    def analyze
      ordered_file_scan do |path|
        content = read_file_content(path)
        next if path.ends_with?(".blade.php") || !content.matches?(IMPORT_RE)
        parser = Noir::PhpBlockParser.new(content)
        masked = parser.lexer.masked.join
        namespace = NAMESPACE_RE.match(masked).try { |m| "#{m[1]}\\" } || ""
        found = [] of Tuple(String, Members)
        masked.scan(CLASS_RE) { |m| members(parser, m).try { |members| found << {namespace + m[2], members} } }
        found
      end.each { |found| found.each { |name, members| @bases[name] = members } }
      unless @bases.empty?
        names = @bases.keys.map(&.split('\\').last).uniq!.join('|')
        @subclass_re = /(?<!::)\b(abstract\s+)?(?:(?:final|readonly)\s+)*class\s+([A-Za-z_]\w*)\s+extends\s+(\\?(?:[\w\\]+\\)?(?:#{names}))\b[^{;]*\{/
      end

      super
      return result if @update_paths.empty?
      result.each_with_index do |endpoint, idx|
        file = endpoint.details.code_paths.first?.try(&.path) || next
        custom = @update_paths[composer_project_root(file)]? || next
        endpoint.url = endpoint.url.sub(DEFAULT_UPDATE_PATH, custom)
        result[idx] = endpoint
      end
      result
    end

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      content = read_file_content(path)

      if content.includes?("setUpdateRoute")
        parser = Noir::PhpBlockParser.new(content)
        parser.calls.each do |call|
          next unless call.name == "setUpdateRoute"
          nested = parser.calls.find do |child|
            child.start > call.open && child.stop < call.stop && child.receiver == "Route" && child.name == "post"
          end
          next unless nested
          route = parser.literal(nested.argument(0, "uri")) || next
          root = composer_project_root(path)
          @update_path_lock.synchronize { @update_paths[root] = "/" + route.lstrip('/') }
          break
        end
      end

      imports = content.matches?(IMPORT_RE)
      subclass_re = @subclass_re.try { |re| re if content.matches?(re) }
      return endpoints unless imports || subclass_re

      parser = Noir::PhpBlockParser.new(content)
      masked = parser.lexer.masked.join
      if path.ends_with?(".blade.php")
        if imports && (m = VOLT_RE.match(masked)) && (name = volt_name(path))
          emit(endpoints, parser, masked, m, name, path)
        end
      else
        prefix = component_prefix(masked)
        {imports ? CLASS_RE : nil, subclass_re}.each do |class_re|
          next unless class_re
          masked.scan(class_re) do |decl|
            # Abstract base components are never mounted.
            next if decl[1]?
            # A same-named class from another namespace is not the base.
            inherited = decl[3]?.try { |base| @bases[qualified_name(masked, base)]? }
            next if decl[3]? && inherited.nil?
            emit(endpoints, parser, masked, decl, prefix + kebab(decl[2]), path, inherited)
          end
        end
      end
      endpoints
    rescue e
      logger.debug "Error analyzing Livewire component #{path}: #{e}"
      Noir::SkippedFiles.record(tech, path, e.message.presence || e.class.name)
      [] of Endpoint
    end

    private def members(parser : Noir::PhpBlockParser, decl : Regex::MatchData) : Members?
      props = [] of Param
      actions = [] of Noir::PhpClassMembers::Member
      Noir::PhpClassMembers.each(parser, decl.end(0) - 1) do |member|
        next if member.static
        if member.method
          actions << member unless member.name.matches?(LIFECYCLE_RE) || member.prelude.matches?(COMPUTED_RE)
        elsif !member.readonly && !member.prelude.matches?(LOCKED_RE)
          props << Param.new(member.name, "", "json")
        end
      end
      {props, actions}
    end

    private def emit(endpoints : Array(Endpoint), parser : Noir::PhpBlockParser, masked : String,
                     decl : Regex::MatchData, name : String, path : String, inherited : Members? = nil)
      props, actions = members(parser, decl) || return
      own_actions = actions.size
      if inherited
        inherited[0].each { |prop| props << prop unless props.any? { |p| p.name == prop.name } }
        inherited[1].each { |action| actions << action unless actions.any? { |a| a.name == action.name } }
      end
      decl_line = line_number_for_index(masked, decl.begin(0))

      v2 = livewire_v2?(path)
      if actions.empty?
        return if props.empty?
        url = v2 ? "#{V2_MESSAGE_PATH}#{name}" : "#{DEFAULT_UPDATE_PATH}##{name}"
        endpoints << Endpoint.new(url, "POST", props,
          Details.new(PathInfo.new(path, decl_line)))
        return
      end

      actions.each_with_index do |action, idx|
        params = props.dup
        action.args.each { |arg| params << Param.new(arg, "", "json") unless params.any? { |p| p.name == arg } }
        url = v2 ? "#{V2_MESSAGE_PATH}#{name}##{action.name}" : "#{DEFAULT_UPDATE_PATH}##{name}.#{action.name}"
        endpoints << Endpoint.new(url, "POST", params,
          # An inherited action is reported at the subclass declaration.
          Details.new(PathInfo.new(path, idx < own_actions ? action.line : decl_line)))
      end
    end

    USE_RE = /^\s*use\s+\\?([\w\\]+)(?:\s+as\s+(\w+))?\s*;/m

    # `written` as PHP resolves it in this file: `\A\B` as is, else through
    # a `use` import of its first segment, else under the file's namespace.
    private def qualified_name(masked : String, written : String) : String
      return written.lchop('\\') if written.starts_with?('\\')
      head, sep, rest = written.partition('\\')
      masked.scan(USE_RE) do |m|
        next unless (m[2]? || m[1].split('\\').last) == head
        return sep.empty? ? m[1] : "#{m[1]}\\#{rest}"
      end
      NAMESPACE_RE.match(masked).try { |m| "#{m[1]}\\#{written}" } || written
    end

    private def livewire_v2?(path : String) : Bool
      root = composer_project_root(path)
      return false if root.empty?
      @update_path_lock.synchronize do
        @v2_roots.fetch(root) do
          constraint = (JSON.parse(read_file_content(File.join(root, "composer.json")))["require"]["livewire/livewire"].as_s rescue "")
          @v2_roots[root] = constraint.matches?(V2_MAJOR) && !constraint.matches?(LATER_MAJOR)
        end
      end
    end

    # `App\Livewire\Posts` → `posts.` — the namespace below the last
    # `Livewire` segment, which is how Livewire names discovered classes.
    private def component_prefix(masked : String) : String
      ns = masked.match(NAMESPACE_RE).try(&.[1]) || return ""
      segments = ns.split('\\')
      idx = segments.rindex("Livewire") || return ""
      segments[(idx + 1)..].map { |seg| kebab(seg) + "." }.join
    end

    # `resources/views/livewire/posts/edit.blade.php` → `posts.edit`.
    private def volt_name(path : String) : String?
      rel = base_relative_path(path)
      VIEW_DIRS.each do |dir|
        if idx = rel.index(dir)
          return rel[(idx + dir.size)..].rchop(".blade.php").gsub('/', '.')
        end
      end
      nil
    end

    # Laravel's `Str::kebab`: keep acronym runs together (`XMLParser` →
    # `xml-parser`) and separate ordinary word boundaries.
    private def kebab(name : String) : String
      name.gsub(/([A-Z]+)([A-Z][a-z])/, "\\1-\\2")
        .gsub(/([a-z\d])([A-Z])/, "\\1-\\2").downcase
    end
  end
end
