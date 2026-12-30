require "./ruby_route_extractor"

module Noir
  # Which Sinatra apps are handed to the `registered` and `included` hooks of
  # extension modules, as the calls that register or include those modules show.
  class SinatraExtensions
    alias Index = RubySourceIndex
    alias Key = {String, String} # A module by full name, and the name of its hook.

    CLASSIC = "Sinatra::Application"
    CALLS   = {"register" => "registered", "include" => "included", "helpers" => "included"} # The hook each runs.
    HOOK    = /\bdef\s+(?:[\w:]+\s*\.\s*)?(?:registered|included)\b/
    CALL    = /\b(?:register|include|helpers)\b/
    NEUTRAL = %w[configure disable enable helpers include register run! set use] # Calls on an app that do not hand it on.
    LOADER  = /\bBuilder\s*\.\s*(?:load|new_from|parse)_/                        # Runs a rackup file from code, which may map all of it.

    # `app` is the class that the call in `path` registers on, inside `namespaces`:
    # files, each with calls in it, outermost first.
    record Target, app : String, path : String, namespaces = [] of {String, Array(Int32)}

    @hooks = Hash(Key, Array({String, Int32})).new { |hash, key| hash[key] = [] of {String, Int32} }
    @registrations = Hash(Key, Array({String | Key, String, Array(Int32)})).new { |hash, key| hash[key] = [] of {String | Key, String, Array(Int32)} }
    @targets = {} of Key => Array(Target)
    @scopes = {} of String => Array({String, Index::Scope})?
    @hosts = {} of {String, String?} => Array(Target)?
    @code = {} of String => String
    @known = {} of String => Set(String)
    @defined = Hash(Key, Int32).new(0)
    @live = Hash(String, Hash(Int32, Array(Target))).new { |hash, key| hash[key] = {} of Int32 => Array(Target) }

    def initialize(@sources : Array(String), @read : Proc(String, String))
      return unless find_hooks && @sources.none? { |path| @read.call(path).matches?(LOADER) }
      names = @hooks.keys.map(&.[0].split("::").last).to_set
      @sources.each do |path|
        source = @read.call(path)
        find_registrations(path, Index.parse(source), names) if source.matches?(CALL) && names.any? { |name| source.includes?(name) }
      end
      @hooks.each do |key, places|
        # As the guide has it, an extension registers itself on the classic app too.
        found = targets(key).reject { |target| target.app == CLASSIC && !classic?(target.path) }
        places.each { |path, hook| @live[path][hook] = found } unless found.empty?
        found.each(&.namespaces.each { |path, _| @live[path] })
      end
    end

    # Whether a hook in `path` is handed an app, or a namespace there is.
    def live?(path : String) : Bool
      @live.has_key?(path)
    end

    # What has the app of `target` as middleware or inherits from it. Empty when the app is
    # at `/`. nil when that is not sure, as for any mention of the app that is not read here.
    def hosts(target : Target) : Array(Target)?
      rackup = rackup_root(target.path)
      @hosts.fetch({target.app, rackup}) { |key| @hosts[key] = find_hosts(target.app, rackup) }
    end

    # The directory of the nearest rackup file above `path`.
    private def rackup_root(path : String) : String?
      rackups.select { |root| path.starts_with?("#{root}/") }.max_by?(&.size)
    end

    private getter rackups : Array(String) { @sources.select(&.ends_with?(".ru")).map { |file| File.dirname(file) }.uniq! }

    # `rackup` is the directory whose rackup files run the app, nil when none is above it.
    # Those of another service may run a class with the same name.
    private def find_hosts(app : String, rackup : String?) : Array(Target)?
      found, rooted, name = [] of Target, false, app.split("::").last
      heads = scopes(name).try(&.count { |_, scope| scope.name == app && !scope.superclass.empty? })
      @sources.each do |path|
        next unless (source = @read.call(path)).includes?(name)
        index = Index.parse(source)
        read = index.scopes.count(&.name.split("::").last.==(name))
        index.scopes.select(&.superclass.split("::").last.==(name)).each do |scope|
          read += 1
          found << Target.new(scope.name, path) if (parent(scope) || return) == app
        end
        index.calls.each do |call|
          return if call.owner == app && call.arguments.any?(&.text.ends_with?("self"))
          next read += 1 if call.name.in?(NEUTRAL) && call.receiver.split("::").last == name && call.ancestors.all? { |id| index.calls[id].has_block }
          served = call.arguments.first?.try(&.text.rchop(".new")) if call.name.in?("run", "use")
          next unless served && served.split("::").last == name
          read += 1
          next if (served.lchop("::") == CLASSIC ? CLASSIC : locate(served, nesting(call, index), path) || return) != app
          next rooted ||= rackup ? File.dirname(path) == rackup : heads == 1 if path.ends_with?(".ru") && call.ancestors.empty? && SinatraExtensions.placed?(call, index)
          on, namespaces = (registered_on(path, call, index) if call.name == "use") || return
          return if !on.is_a?(String) || !namespaces.empty? || (on == CLASSIC && path.ends_with?(".ru"))
          found << Target.new(on, path)
        end
        return if read != code(path).scan(/\b#{name}\b/).size
      end
      # An app that nothing mentions runs by itself, unless a rackup file tells what runs.
      rooted ? found.clear : (found if found.present? || rackups.empty?)
    end

    private def code(path : String) : String
      @code[path] ||= Index.uncommented(@read.call(path))
    end

    # Whether a `run`, `use` or `Rack::URLMap` in a rackup file is where the `map`s
    # around it say, and not kept for later or handed to something else.
    def self.placed?(call : Index::Call, index : Index) : Bool
      around = call.ancestors.map { |id| index.calls[id] }
      return false if call.in_method || call.scope || index.apart?(call) || (call.name == "new" ? around.none?(&.name.==("run")) : !call.receiver.empty?)
      around.all? { |outer| outer.receiver.empty? && outer.name.in?("map", "run") }
    end

    def targets(path : String, hook : Int32) : Array(Target)
      @live[path]?.try(&.[hook]?) || [] of Target
    end

    # Ruby's lookup of a class or module in the scan: each scope of `nesting`,
    # then top level. nil when that is not sure.
    def locate(reference : String, nesting : Array(String), path : String? = nil) : String?
      return unless reference.matches?(RubyConstantTable::NAME)
      name = reference.lchop("::")
      last = name.split("::").last
      found = scopes(last) || return
      known = @known[last] ||= found.map(&.[1].name).to_set
      return (name if known.includes?(name)) if reference.starts_with?("::")
      nesting.each { |scope| return "#{scope}::#{name}" if known.includes?("#{scope}::#{name}") }
      return unless known.includes?(name)
      # What the innermost scope inherits or includes is searched before top level.
      parents = ancestors(nesting.first? || return name)
      outer = known.compact_map { |full| full.rchop("::#{name}") if full.ends_with?("::#{name}") }
      name unless outer.any? { |owner| parents.includes?(owner) || (path && @read.call(path).matches?(/\b(?:include|prepend)\b[^\n]*\b#{owner.split("::").last}\b/)) }
    end

    # The superclasses of `klass`, up to one that the scan does not define.
    def ancestors(klass : String, found = Set(String).new) : Set(String)
      (scopes(klass.split("::").last) || return found).each do |_, scope|
        name = parent(scope) if scope.name == klass
        ancestors(name, found) if name && found.add?(name)
      end
      found
    end

    # The classes and modules called `name` and their files, nil if it is assigned.
    private def scopes(name : String) : Array({String, Index::Scope})?
      @scopes.fetch(name) do
        files = @sources.select { |path| @read.call(path).includes?(name) }
        next @scopes[name] = nil if files.any? { |path| @read.call(path).matches?(/\b#{name}[ \t]*=(?![=~>])/) }
        @scopes[name] = files.flat_map { |path| Index.parse(@read.call(path)).scopes.select(&.name.split("::").last.==(name)).map { |scope| {path, scope} } }
      end
    end

    private def parent(scope : Index::Scope) : String?
      name = scope.superclass.lchop("::")
      name.in?("Sinatra::Base", CLASSIC) ? name : locate(scope.superclass, scope.nesting[1..])
    end

    # Whether every definition of `klass` with a superclass makes it a Sinatra app.
    private def app?(klass : String, seen = Set(String).new) : Bool
      return true if klass.in?("Sinatra::Base", CLASSIC)
      heads = (scopes(klass.split("::").last) || return false).map(&.[1]).select { |scope| scope.name == klass && !scope.superclass.empty? }
      seen.add?(klass) && !heads.empty? && heads.all? { |scope| parent(scope).try { |name| app?(name, seen.dup) } }
    end

    # Notes the hooks that add routes or extensions; false when none adds a route.
    private def find_hooks : Bool
      routes = false
      @sources.each do |path|
        source = @read.call(path)
        next unless source.matches?(HOOK)
        index = Index.parse(source)
        index.hooks.each { |hook| @defined[{hook.owner, hook.name}] += 1 }
        used = index.calls.compact_map do |call|
          verb = call.name == "route" || call.name.in?(RubyRouteExtractor::HTTP_VERBS)
          hook = RubyRouteExtractor.target(call, index, hooks: true).try(&.hook) if verb || CALLS.has_key?(call.name)
          routes ||= verb && !hook.nil?
          hook
        end
        used.uniq.each { |id| @hooks[{index.hooks[id].owner, index.hooks[id].name}] << {path, id} }
      end
      routes
    end

    private def find_registrations(path : String, index : Index, names : Set(String)) : Nil
      index.calls.each do |call|
        next unless hook = CALLS[call.name]?
        modules = call.arguments.select { |arg| arg.kind.in?("constant", "scope_resolution") && names.includes?(arg.text.split("::").last) }
        on, namespaces = registered_on(path, call, index) || next
        modules.each do |argument|
          key = {locate(argument.text, nesting(call, index), path) || next, hook}
          @registrations[key] << {on, path, namespaces} if @hooks.has_key?(key)
        end
      end
    end

    private def nesting(call : Index::Call, index : Index) : Array(String)
      call.scope.try { |id| index.scopes[id].nesting } || [] of String
    end

    # What `call` registers a module on, and the namespaces around it there.
    private def registered_on(path : String, call : Index::Call, index : Index) : {String | Key, Array(Int32)}?
      target = RubyRouteExtractor.target(call, index, hooks: true)
      if hook = target.try(&.hook).try { |id| index.hooks[id] }
        return { {hook.owner, hook.name}, target.try(&.scopes) || [] of Int32 }
      end
      return if call.in_method || index.apart?(call)
      # Of other blocks it is not known what they run on, or whether.
      namespaces = RubyRouteExtractor.reach(call, index) || return
      app = (target ? call.owner : call.receiver).lchop("::")
      # At top level, and on `Sinatra` itself, only the DSL reaches the classic app.
      app = CLASSIC if app.in?("", "Sinatra") && call.name != "include"
      app = locate(call.receiver, nesting(call, index), path) || return unless target || app == CLASSIC
      {app, target ? namespaces : [] of Int32} if !app.empty? && app?(app)
    end

    private def targets(key : Key) : Array(Target)
      @targets[key]?.try { |known| return known }
      @targets[key] = [] of Target # ends modules that register each other
      return @targets[key] unless sole?(key)
      @targets[key] = @registrations.fetch(key) { [] of {String | Key, String, Array(Int32)} }.flat_map do |on, path, namespaces|
        around = [{path, namespaces}].reject(&.[1].empty?)
        next [Target.new(on, path, around)] if on.is_a?(String)
        targets(on).map { |target| target.copy_with(namespaces: target.namespaces + around) }
      end.uniq!
    end

    # Whether the scan has one module with this name. Only files below one named
    # as the hook's file, as `auth/` is for `auth.rb`, may open it again.
    private def sole?(key : Key) : Bool
      file = @hooks[key]?.try { |places| places.first[0] if places.size == 1 && @defined[key] == 1 } || return false
      (scopes(key[0].split("::").last) || return false).all? { |path, scope| scope.name != key[0] || path == file || path.starts_with?("#{file.rchop(".rb")}/") }
    end

    # Whether the classic app runs, for a call in `path`: the nearest rackup files
    # have to hand it on. Without any, something has to load or name it.
    private def classic?(path : String) : Bool
      rackups = @sources.select(&.ends_with?(".ru")).group_by { |file| File.dirname(file) }
      return @sources.any? { |file| @read.call(file).matches?(/^\s*require\b\W*sinatra["']|^[^#\n]*\b#{CLASSIC}\b/m) } if rackups.empty?
      root = rackups.keys.select { |dir| path.starts_with?("#{dir}/") }.max_by?(&.size)
      (root ? rackups[root] : rackups.values.flatten).any? { |file| @read.call(file).matches?(/^[^#\n]*(?<!< )\b#{CLASSIC}\b(?!\.(?!new\b))/m) }
    end
  end
end
