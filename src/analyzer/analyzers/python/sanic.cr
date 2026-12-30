require "../../../miniparsers/python_request_fields"
require "../../engines/python_engine"
require "./python_helper"

module Analyzer::Python
  class Sanic < PythonEngine
    analyzer_for "python_sanic"

    alias Syntax = Noir::PythonSourceIndex
    alias Router = Tuple(::String, ::String)
    alias Binding = Syntax::Assignment | Syntax::Import | Syntax::Declaration
    # `placed` limits a route to calls whose router is settled (true) or not (false).
    private record Route, file : ::String, row : Int32, receiver : ::String, uri : ::String,
      methods : Array(::String), websocket : Bool, version : ::String?, handler_file : ::String, handler : Int32?, registration : Syntax::Call? = nil, placed : Bool? = nil, member : Syntax::Call? = nil
    # The class or function a handler reference names, with the file that declares it.
    private record Target, file : ::String, declaration : Syntax::Declaration, view : Bool = false
    # The call that builds an "app", "blueprint" or "group", or a "mount" of one.
    # A "doubt" is a mount that may not run or a later change of prefix.
    private record RouterCall, file : ::String, call : Syntax::Call, kind : ::String
    private alias Placement = Tuple(::String?, ::String?)
    # Imports, package re-exports and view variables followed for one reference.
    MAX_HANDLER_HOPS = 12
    # Sanic registers no other verb of a class view.
    VIEW_METHODS = HTTP_CLASS_VIEW_METHODS - ["trace"]

    REQUEST_FIELDS = {"args" => "query", "form" => "form", "files" => "form", "json" => "json",
                      "cookies" => "cookie", "headers" => "header"}
    @sources = {} of ::String => ::String
    @lines = {} of ::String => Array(::String)
    @syntax = {} of ::String => Syntax
    @mounts = {} of Router => Array(::String)
    @groups = {} of Router => ::String
    @versions = {} of Router => ::String
    @prefixes = {} of Router => ::String
    @passed = {} of Tuple(::String, Int32, ::String) => Array(RouterCall)?
    @uses = {} of ::String => Hash(Tuple(::String, Int32), Array(RouterCall))
    @names = {} of ::String => Names
    @loaded = {} of ::String => Bool
    @returns = {} of Tuple(::String, Int32) => Int32?
    @grouped = Set(::String).new
    @rebound = {} of Tuple(::String, ::String) => Set(::String)
    @loads = {} of ::String => Array(Tuple(::String, Int32))

    def analyze
      routes = [] of Route
      each_python_source do |path, base|
        source = @sources[path] ||= read_file_content(path)
        next unless source.includes?("sanic")
        syntax = @syntax[path] ||= Syntax.parse(source)
        declarations, blueprints = Noir::TreeSitterPythonRouteExtractor.extract_decorations_and_blueprints(
          source, ["sanic"], extra_attributes: {"websocket" => "GET"})
        blueprints.each { |bp| @prefixes[{path, bp.name}] = bp.prefix }
        decorators = {} of Int32 => Syntax::Call
        handlers = syntax.functions.to_h { |decl| {decl.name, decl.row} }
        classes = syntax.classes.to_h { |decl| {decl.name, decl.row} }
        syntax.calls.each do |call|
          if call.definition_row
            decorators[call.row] = call
          elsif call.name.in?("add_route", "add_websocket_route", "static")
            collect_route(routes, path, base, call, handlers, classes)
          else
            collect_blueprint(call, base)
          end
        end
        declarations.each do |decl|
          version = decorators[decl.decorator_line]?.try { |call| route_version(call) }
          decl.paths.each do |url|
            routes << Route.new(path, decl.decorator_line, decl.router_name, url, decl.methods,
              decl.attribute_name == "websocket", version, path, decl.def_line, member: decorators[decl.decorator_line]?)
          end
        end
      end
      routes.each { |route| emit_route(route) }
      result
    end

    private def route_version(call : Syntax::Call) : ::String?
      arg = call.args.find(&.keyword.==("version")) || return
      arg.literal || (arg.value if arg.kind == "integer")
    end

    private def collect_blueprint(call : Syntax::Call, base : ::String) : Nil
      if call.name == "blueprint"
        name = call.argument(0, "blueprint").try(&.reference) || return
        prefix = call.args.find(&.keyword.==("url_prefix")).try(&.literal).to_s
        mounts = @mounts[{base, name}] ||= [] of ::String
        mounts << prefix unless mounts.includes?(prefix)
      elsif call.name == "group" && call.receiver.ends_with?("Blueprint")
        @grouped << base
        prefix = call.args.find(&.keyword.==("url_prefix")).try(&.literal).to_s
        version = route_version(call)
        call.args.each do |arg|
          next unless arg.keyword.nil? && arg.kind == "identifier"
          @groups[{base, arg.value}] = prefix
          @versions[{base, arg.value}] ||= version if version
        end
      elsif call.name.ends_with?("Blueprint") && (name = call.binding) && (version = route_version(call))
        @versions[{base, name}] ||= version
      end
    end

    private def collect_route(routes : Array(Route), path : ::String, base : ::String, call : Syntax::Call,
                              handlers : Hash(::String, Int32), classes : Hash(::String, Int32)) : Nil
      return if call.receiver.empty?
      index = call.name == "static" ? 0 : 1
      uri = call.argument(index, "uri") || call.argument(index, "path") || call.argument(index, "uri_template") || return
      url = uri.literal || return
      version = route_version(call)
      if call.name == "static"
        routes << Route.new(path, call.row, call.receiver, url, ["GET"], false, version, path, nil, member: call)
        return
      end
      name = call.argument(0, "handler").try(&.reference) || return
      methods = call.methods
      syntax = @syntax[path]
      target = handler_target(path, call, name)
      if name.ends_with?(".as_view") || target.try(&.view)
        klass = classes[name.rchop(".as_view")]?
        named = (klass.try { |row| syntax.methods_by_scope[row]? } || [] of Syntax::Declaration).select do |member|
          HTTP_METHODS.includes?(member.name) && (methods.empty? || methods.includes?(member.name.upcase))
        end
        # The name can stand for another class where the call reads it.
        placed = false if target && {target.file, target.declaration.row} != {path, klass}
        named.each do |member|
          routes << Route.new(path, call.row, call.receiver, url, [member.name.upcase], false, version, path, member.row, call, placed)
        end
        target.try { |found| view_methods(found) }.try &.each do |file, member|
          next if placed.nil? && named.any?(&.same?(member))
          routes << Route.new(path, call.row, call.receiver, url, [member.name.upcase], false, version, file, member.row, call, true)
        end
        return
      end
      file = path
      handler = handlers[name]?
      if name.starts_with?("self.") && (scope = call.scope) && (owner = syntax.function_rows[scope]?.try(&.scope))
        handler = syntax.methods_by_scope[owner]?.try(&.find(&.name.==(name.lchop("self.")))).try(&.row)
      end
      if handler.nil? && (external = resolve_external_handler(name, path, find_imported_modules(base, path, @sources[path]))) && File.exists?(external[0])
        file = external[0]
        handler = syntax_for(file).functions.find(&.name.==(external[1])).try(&.row)
      end
      if target
        placed = true unless handler
        return if placed && methods.empty? && call.argument(2, "methods")
        file, handler = target.file, target.declaration.row
      end
      return unless handler
      methods = ["GET"] if methods.empty?
      # The prefix of a blueprint built in this file is known by name.
      routes << Route.new(path, call.row, call.receiver, url, methods, call.name == "add_websocket_route", version, file, handler, (call if placed || !@prefixes.has_key?({path, call.receiver})), placed, call)
    end

    private def source_of(file : ::String) : ::String
      @sources[file] ||= read_file_content(file)
    end

    private def lines_of(file : ::String) : Array(::String)
      @lines[file] ||= source_of(file).lines
    end

    private def syntax_for(file : ::String) : Syntax
      @syntax[file] ||= Syntax.parse(source_of(file))
    end

    # The view class or function passed to `add_route`. Nil when the call
    # site does not settle it, so the caller keeps its lookup by name.
    private def handler_target(path : ::String, call : Syntax::Call, reference : ::String) : Target?
      if call.argument(0, "handler").try(&.kind) == "call"
        target = view_of(resolve(path, reference.rchop(".as_view"), call.scope, call.row)) if reference.ends_with?(".as_view")
      else
        target = resolve(path, reference, call.scope, call.row)
      end
      target if target && (target.view ? call.name == "add_route" : !class?(target))
    end

    private def class?(target : Target) : Bool
      syntax_for(target.file).class_rows[target.declaration.row]? == target.declaration
    end

    private def view_of(target : Target?) : Target?
      Target.new(target.file, target.declaration, true) if target && !target.view && class?(target)
    end

    # The class, function or view variable a dotted name stands for.
    private def resolve(path : ::String, reference : ::String, scope : Int32? = nil, row : Int32 = Int32::MAX, hops : Int32 = 0) : Target?
      file, bound = locate(path, reference, scope, row, hops) || return
      return Target.new(file, bound) if bound.is_a?(Syntax::Declaration)
      callee = syntax_for(file).call_at_byte(bound.start_byte).try(&.callee) if bound.kind == "call"
      view_of(resolve(file, callee.rchop(".as_view"), bound.scope, bound.row, hops + 1)) if callee && callee.ends_with?(".as_view")
    end

    # Follow a dotted name from the place that reads it to its declaration.
    private def locate(path : ::String, reference : ::String, scope : Int32? = nil, row : Int32 = Int32::MAX, hops : Int32 = 0) : Tuple(::String, Syntax::Declaration | Syntax::Assignment)?
      return if hops > MAX_HANDLER_HOPS
      head, _, tail = reference.partition('.')
      bound = sole_binding(path, head, scope, row) || return
      return locate_import(path, bound.target, tail, hops) if bound.is_a?(Syntax::Import)
      return if !tail.empty? || (bound.is_a?(Syntax::Assignment) && !bound.targets.empty?)
      {path, bound}
    end

    private def locate_import(path : ::String, target : ::String, tail : ::String, hops : Int32) : Tuple(::String, Syntax::Declaration | Syntax::Assignment)?
      from, _, name = target.rpartition('.')
      parts = tail.empty? ? [] of ::String : tail.split('.')
      from.empty? ? (from = name) : parts.unshift(name)
      # A namespace package has no file of its own; its modules do.
      while (files = module_files(path, from)).empty?
        from = submodule(from, parts.shift? || return)
      end
      return unless files.size == 1
      file = files.first
      # `package.name` is what `__init__.py` binds to it, else the submodule.
      while (name = parts.first?) && File.basename(file) == "__init__.py" && (nested = module_files(file, ".#{name}").first?)
        if bindings(file, name, nil).present? || changes(file, name, nil).present?
          bound = sole_binding(file, name)
          return unless bound.is_a?(Syntax::Import)
          from, _, original = bound.target.rpartition('.')
          break if module_files(file, from) == [nested]
          return unless module_files(file, submodule(from, original)) == [nested]
        end
        file = nested
        parts.shift
      end
      locate(file, parts.join('.'), hops: hops + 1) unless parts.empty?
    end

    private def submodule(package : ::String, name : ::String) : ::String
      package.empty? || package.ends_with?('.') ? "#{package}#{name}" : "#{package}.#{name}"
    end

    # Files the module `dotted` can be for an import in `path`. Any directory
    # from the file's own up to the scan base may be on `sys.path`.
    private def module_files(path : ::String, dotted : ::String) : Array(::String)
      name = dotted.lstrip('.')
      base = python_base_path_for(path)
      dirs = [File.dirname(path)]
      if name.size < dotted.size
        (dotted.size - name.size - 1).times { dirs[0] = File.dirname(dirs[0]) }
      else
        while (parent = File.dirname(dirs.last)) != dirs.last && Noir::PathScope.under_root?(parent, base)
          dirs << parent
        end
      end
      dirs.compact_map do |dir|
        file = name.empty? ? File.join(dir, "__init__.py") : Noir::ImportGraph::Python.find_imported_symbols(dir, path, "import #{name}")[name]?.try(&.first)
        file = file.try { |found| CodeLocator.instance.source_path?(found) }
        file if file && Noir::PathScope.under_root?(file, base)
      end.uniq!
    end

    private def bindings(path : ::String, name : ::String, scope : Int32?) : Array(Binding)
      names_of(path).bindings[{name, scope}]? || [] of Binding
    end

    # Loop targets, `del`, `with ... as`, `except ... as` and import statements.
    private def changes(path : ::String, name : ::String, scope : Int32?) : Array(Syntax::Invalidation)
      names_of(path).changes[{name, scope}]? || [] of Syntax::Invalidation
    end

    # What binds each name of a file, by scope. `global` has the names that a function
    # binds outside of it, `star` the last row with a star import.
    private class Names
      getter bindings = {} of Tuple(::String, Int32?) => Array(Binding)
      getter changes = {} of Tuple(::String, Int32?) => Array(Syntax::Invalidation)
      getter global = Set(::String).new
      getter star = -1

      def initialize(syntax : Syntax, lines : Array(::String))
        {syntax.assignments, syntax.imports, syntax.functions, syntax.classes}.each do |records|
          records.each do |record|
            names = record.is_a?(Syntax::Assignment) ? [record.name].concat(record.targets).uniq! : [record.name]
            names.each { |name| (@bindings[{name, record.scope}] ||= [] of Binding) << record }
            next unless inner = record.scope
            @global << record.name unless syntax.local_names(inner).try(&.includes?(record.name))
          end
        end
        syntax.invalidations.each do |change|
          change.names.uniq.each { |name| (@changes[{name, change.scope}] ||= [] of Syntax::Invalidation) << change }
        end
        @star = lines.rindex(&.matches?(/\A\s*from\s.*\bimport\s*\*/)) || -1
      end
    end

    private def names_of(path : ::String) : Names
      @names[path] ||= Names.new(syntax_for(path), lines_of(path))
    end

    # The scope whose `name` is read from `scope`, and whether it is a parameter.
    private def owner_of(path : ::String, name : ::String, scope : Int32?) : Tuple(Int32?, Bool)?
      syntax, start = syntax_for(path), scope
      # A class body is not a closure for the methods in it.
      while (scope != start && syntax.class_rows.has_key?(scope)) || (bindings(path, name, scope).empty? && changes(path, name, scope).empty?)
        inner = syntax.scope_declaration(scope) || return
        return {scope, true} if inner.params.any?(&.name.lstrip('*').==(name))
        scope = inner.scope
      end
      {scope, false}
    end

    # The one unconditional binding of `name` that `scope` reads at `row`. Nil
    # when it is bound twice, under a condition, by a parameter or not at all.
    private def sole_binding(path : ::String, name : ::String, scope : Int32? = nil, row : Int32 = Int32::MAX) : Binding?
      # `global name` lets a function replace the binding other scopes read.
      return if names_of(path).global.includes?(name)
      owner, _ = owner_of(path, name, scope) || return
      bound = (found = bindings(path, name, owner)).first? || return
      return if owner == scope && bound.row >= row
      # A later star import can replace a module-level name.
      return if owner.nil? && names_of(path).star > bound.row
      writes = changes(path, name, owner)
      certain = found.size == 1 && writes.empty? && !(bound.is_a?(Syntax::Assignment) && (bound.conditional || !bound.branch.always?))
      if bound.is_a?(Syntax::Import)
        # `import pkg.a` and `import pkg.b` bind the same `pkg`.
        certain = writes.size <= found.size && writes.none?(&.conditional) &&
                  found.all? { |other| other.is_a?(Syntax::Import) && other.target == bound.target && other.branch.always? }
      end
      bound if certain
    end

    # Verbs of a class view and its bases, with the file declaring each. A verb bound
    # twice or under a condition is left out, and still hides an inherited one.
    private def view_methods(target : Target) : Array(Tuple(::String, Syntax::Declaration))
      methods = [] of Tuple(::String, Syntax::Declaration)
      bound = Set(::String).new
      classes = lineage(target).compact
      # A base may take verbs from the classes that inherit from it.
      return methods if classes.skip(1).any? { |base| bindings(base.file, "__init_subclass__", base.declaration.row).present? }
      classes.each do |klass|
        file, row = klass.file, klass.declaration.row
        return methods.clear if bindings(file, "as_view", row).present? || redecorated?(file, klass.declaration)
        rebound = verbs_set_later(file, klass.declaration.name)
        VIEW_METHODS.each do |verb|
          next bound << verb if rebound.includes?(verb)
          next if bindings(file, verb, row).empty? && changes(file, verb, row).empty?
          member = sole_binding(file, verb, row) if bound.add?(verb)
          methods << {file, member} if member.is_a?(Syntax::Declaration) && always_runs?(file, row, member.row)
        end
      end
      methods
    end

    # Verbs that code outside of the class `name` sets or deletes, as `View.post = None` does.
    private def verbs_set_later(file : ::String, name : ::String) : Set(::String)
      @rebound.fetch({file, name}) do
        verbs = VIEW_METHODS.join('|')
        write = /\b#{name}\.(#{verbs})[ \t]*=(?!=)|\bdel[ \t]+(?:[\w.]+,[ \t]*)*(?:\w+\.)*#{name}\.(#{verbs})\b|\b(?:set|del)attr\([ \t]*(?:\w+\.)*#{name}[ \t]*,[ \t]*["'](#{verbs})["']/
        base = python_base_path_for(file)
        found = Set(::String).new
        python_source_files.each do |path|
          next unless python_base_path_for(path) == base && (source = source_of(path)).includes?(name)
          source.scan(write) { |match| found << (match[1]? || match[2]? || match[3]) }
        end
        @rebound[{file, name}] = found
      end
    end

    # Whether a decorator from the scan, which may replace verbs, is on `klass`.
    private def redecorated?(file : ::String, klass : Syntax::Declaration) : Bool
      lines = lines_of(file)
      first = last = klass.row
      while first > 0 && lines[first - 1].matches?(/\A\s*@/)
        first -= 1
      end
      while lines[last]?.try(&.matches?(/\A\s*@/))
        last += 1
      end
      lines[first...last].any? do |line|
        name = line[/\A\s*@([\w.]+)/, 1]? || next
        !locate(file, name, klass.scope, klass.row).nil?
      end
    end

    # Whether the statement at `row` runs whenever its scope does: nothing
    # but functions and classes around it and no conditional return before it.
    private def always_runs?(path : ::String, scope : Int32?, row : Int32, column : Int32? = nil) : Bool
      lines = lines_of(path)
      margin = lines[row].index(/\S/)
      return false unless column.nil? || column == margin
      owner = syntax_for(path).scope_declaration(scope) || return margin == 0
      start = owner.body_row
      return false unless 0 <= owner.row < start && lines[start].index(/\S/) == margin && always_runs?(path, owner.scope, owner.row)
      first_return(path, owner).try(&.>=(row)) != false
    end

    # The row of the first `return` of a function itself, not of one inside it.
    private def first_return(path : ::String, owner : Syntax::Declaration) : Int32?
      @returns.fetch({path, owner.row}) do |key|
        lines, row, found = lines_of(path), owner.body_row, nil
        inner = syntax_for(path).functions.select { |function| owner.body_row <= function.row <= owner.end_row }.sort_by!(&.row)
        while found.nil? && row <= owner.end_row && row < lines.size
          while (nested = inner.first?) && nested.row <= row
            row = Math.max(row, nested.end_row + 1)
            inner.shift
          end
          break if row > owner.end_row || row >= lines.size
          found = row if lines[row].matches?(/(\A|:)\s*return\b/)
          row += 1
        end
        @returns[key] = found
      end
    end

    # The class and its bases in method resolution order. Ends with nil at a
    # base the scan cannot read, which can replace what comes after it.
    private def lineage(target : Target, hops : Int32 = 0) : Array(Target?)
      return [nil] of Target? if hops > MAX_HANDLER_HOPS
      file, klass = target.file, target.declaration
      classes = [Target.new(file, klass)] of Target?
      klass.bases.each do |base|
        next if base == "object" || base.includes?('=') || syntax_for(file).import_target(base, klass.scope, klass.row) == "sanic.views.HTTPMethodView"
        parent = view_of(resolve(file, base, klass.scope, klass.row))
        classes.concat(parent ? lineage(parent, hops + 1) : [nil])
        break unless classes.last
      end
      # A base shared by two parents comes after both.
      classes.reverse.uniq!(&.try { |found| {found.file, found.declaration.row} }).reverse!
    end

    # What a call builds: "app", "blueprint", "group" or something else.
    private def router_kind(path : ::String, call : Syntax::Call) : ::String?
      head, _, tail = call.callee.partition('.')
      return unless (bound = sole_binding(path, head, call.scope, call.row)).is_a?(Syntax::Import)
      case tail.empty? ? bound.target : "#{bound.target}.#{tail}"
      when /\Asanic\.(app\.)?Sanic(\.get_app)?\z/          then "app" unless call.scope && tail.ends_with?("get_app")
      when /\Asanic\.(blueprints\.)?Blueprint(\.group)?\z/ then tail.ends_with?("group") ? "group" : "blueprint"
      end
    end

    # The routers a name can hold where it is read. Nil when unknown.
    private def routers(path : ::String, reference : ::String, scope : Int32?, row : Int32, hops : Int32 = 0) : Array(RouterCall)?
      return if hops > MAX_HANDLER_HOPS
      owner, parameter = owner_of(path, reference, scope) || {nil, false}
      return syntax_for(path).function_rows[owner]?.try { |function| passed_routers(path, function, reference, hops) } if owner && parameter
      file, bound = locate(path, reference, scope, row) || return
      return unless bound.is_a?(Syntax::Assignment)
      return routers(file, bound.value, bound.scope, bound.row, hops + 1) if bound.kind.in?("identifier", "attribute")
      built_router(file, bound.start_byte) if bound.kind == "call"
    end

    private def built_router(file : ::String, start_byte : Int32) : Array(RouterCall)?
      call = syntax_for(file).call_at_byte(start_byte) || return
      router_kind(file, call).try { |kind| [RouterCall.new(file, call, kind)] }
    end

    # Routers the callers of `function` pass as its parameter `name`. Nil
    # when one of them passes something unknown or may not run.
    private def passed_routers(path : ::String, function : Syntax::Declaration, name : ::String, hops : Int32) : Array(RouterCall)?
      key = {path, function.row, name}
      return @passed[key] if @passed.has_key?(key)
      @passed[key] = nil # a recursive call settles nothing
      index = function.params.index(&.name.==(name)) || return
      found = [] of RouterCall
      python_source_files.each do |file|
        next unless python_base_path_for(file) == python_base_path_for(path) && source_of(file).includes?(function.name)
        syntax = syntax_for(file)
        names = syntax.imports.select(&.target.ends_with?(".#{function.name}")).map(&.name) << function.name
        syntax.calls.each do |call|
          next unless names.includes?(call.name)
          callee = resolve(file, call.callee, call.scope, call.row)
          next if callee && !callee.declaration.same?(function)
          arg = call.argument(index, name)
          given = arg.try { |value| routers(file, value.value, call.scope, call.row, hops + 1) }
          next unless callee || given
          return unless callee && arg && given && call.args.none?(&.kind.==("list_splat")) && certain?(file, call, arg.value)
          found.concat(given)
        end
      end
      @passed[key] = found.uniq! unless found.empty?
    end

    # Whether `call` surely changes the router `name`: it always runs, and
    # not in a function that takes the router from outside, which may be unused.
    private def certain?(path : ::String, call : Syntax::Call, name : ::String) : Bool
      head = name.partition('.').first
      return false unless call.branch.always? && always_runs?(path, call.scope, call.row, (call.column unless call.definition_row)) && (found = owner_of(path, head, call.scope))
      imported = bindings(path, head, found[0]).any?(Syntax::Import)
      call.scope ? found[0] == call.scope && !imported : !imported || loaded?(path)
    end

    IMPORT = /^[ \t]*(?:from[ \t]+([\w.]+)[ \t]+import[ \t]*(\([^)]*\)|[^\n#;]*)|import[ \t]+([^\n#;]+))/m

    # Whether another file imports the module at `path`.
    private def loaded?(path : ::String) : Bool
      @loaded.fetch(path) do
        name = File.basename(path) == "__init__.py" ? File.basename(File.dirname(path)) : File.basename(path, ".py")
        base = python_base_path_for(path)
        @loaded[path] = python_source_files.any? do |file|
          next if file == path || python_base_path_for(file) != base
          # `from . import x` runs a package without naming it.
          next unless source_of(file).includes?(name) || (File.basename(path) == "__init__.py" && source_of(file).matches?(/^[ \t]*from[ \t]+\./m))
          loads(file).any?(&.[0].==(path))
        end
      end
    end

    # The files that import statements of `path` run, packages around a module
    # included, and the row of each statement.
    private def loads(path : ::String) : Array(Tuple(::String, Int32))
      @loads.fetch(path) do
        found = [] of Tuple(::String, Int32)
        source, row, seen = source_of(path), 0, 0
        source.scan(IMPORT) do |match|
          row += source.to_slice[seen...match.byte_begin(0)].count('\n'.ord.to_u8)
          seen = match.byte_begin(0)
          words = (match[2]? || match[3]).gsub(/#[^\n]*/, "").delete("()").split(',').compact_map(&.split.first?)
          words = [match[1]] + words.map { |word| submodule(match[1], word) } if match[1]?
          words.flat_map { |word| packages(word) }.uniq!.each do |dotted|
            module_files(path, dotted).each { |file| found << {file, row} }
          end
        end
        @loads[path] = found
      end
    end

    # `a.b.c` and the packages `a.b` and `a` that importing it runs first.
    private def packages(dotted : ::String) : Array(::String)
      name = dotted.lstrip('.')
      dots = dotted[0, dotted.size - name.size]
      parts = name.split('.', remove_empty: true)
      names = (1..parts.size).map { |size| dots + parts.first(size).join('.') }
      dots.empty? ? names : [dots] + names
    end

    # Mounts and groups of each blueprint, by the call that constructs it.
    private def blueprint_uses(base : ::String) : Hash(Tuple(::String, Int32), Array(RouterCall))
      @uses[base]?.try { |known| return known }
      uses = @uses[base] = Hash(Tuple(::String, Int32), Array(RouterCall)).new { |table, key| table[key] = [] of RouterCall }
      python_source_files.each do |path|
        next unless python_base_path_for(path) == base && source_of(path).matches?(/lueprint|url_prefix/)
        syntax = syntax_for(path)
        syntax.calls.each do |call|
          if call.name == "blueprint"
            args = [call.argument(0, "blueprint")].compact
            app = routers(path, call.receiver, call.scope, call.row) if certain?(path, call, call.receiver)
            kind = app && app.all?(&.kind.==("app")) ? "mount" : "doubt"
          elsif call.name == "setattr" && call.receiver.empty?
            next unless call.args[1]?.try(&.literal.in?("url_prefix", "version", nil))
            args, kind = call.args.first(1), "doubt"
          else
            next unless call.name == "group" && router_kind(path, call) == "group"
            args, kind = call.args.select(&.keyword.nil?), "group"
          end
          args.each do |arg|
            members = arg.kind == "call" ? built_router(path, arg.start_byte) : routers(path, arg.value, call.scope, call.row)
            members.try &.each { |router| uses[{router.file, router.call.start_byte}] << RouterCall.new(path, call, kind) }
          end
        end
        syntax.assignments.each do |write|
          router, _, option = write.name.rpartition('.')
          changed = routers(path, router, write.scope, write.row) if option.in?("url_prefix", "version")
          changed.try &.each { |built| uses[{built.file, built.call.start_byte}] << RouterCall.new(path, built.call, "doubt") }
        end
      end
      uses
    end

    # `url_prefix` and `version` of a call. Nil when one cannot be read.
    # Both take the given positions.
    private def mount_options(path : ::String, call : Syntax::Call, position : Int32 = 99, version_position : Int32 = position + 2) : Placement?
      return if call.args.any? { |arg| arg.kind == "dictionary_splat" || arg.keyword == "version_prefix" }
      if (arg = call.argument(version_position, "version")) && arg.kind != "none"
        version = (arg.literal || (arg.value if arg.kind.in?("integer", "float")) || return).strip('/').lstrip('v')
      end
      arg = call.argument(position, "url_prefix")
      return {nil, version} if arg.nil? || arg.kind == "none"
      constant = sole_binding(path, arg.value, call.scope, call.row).as?(Syntax::Assignment) if arg.kind == "identifier"
      {arg.literal || constant.try(&.literal) || return, version}
    end

    # The one prefix and version a router is served under. Nil when it is never
    # mounted, or mounted in two ways or under a condition. Sanic drops the options
    # of a mount for a route added later, so those need an earlier `site`. A group
    # reads its members when it is mounted.
    private def placement(router : RouterCall, site : Tuple(::String, Int32)?, hops : Int32 = 0) : Placement?
      return if hops > MAX_HANDLER_HOPS
      return {"", nil} if router.kind == "app"
      group = router.kind == "group"
      prefix, version = mount_options(router.file, router.call, group ? 99 : 1) || return
      table = blueprint_uses(python_base_path_for(router.file))
      # A group that nothing mounts or contains adds no route.
      uses = table[{router.file, router.call.start_byte}]?.try(&.reject { |use| use.kind == "group" && !table.has_key?({use.file, use.call.start_byte}) }) || return
      found = uses.map do |use|
        nested = use.kind == "group"
        outer = nested ? placement(use, site, hops + 1) : (mount_options(use.file, use.call) if use.kind == "mount")
        lead, wanted = outer || return
        early = nested || site && (use.file == site[0] ? use.call.row > site[1] : loads(site[0]).none? { |file, row| file == use.file && row < site[1] })
        return if !early && (group || lead || wanted)
        # A mount's own options replace those of a single blueprint.
        next {lead || prefix, wanted || version} unless group || nested
        return if wanted && version && wanted != version
        {Helper.normalized_join(lead || "", prefix || ""), wanted || version}
      end
      found.first if found.uniq.size == 1
    end

    # Where Sanic serves the route that `call` adds. Nil when not certain.
    private def registered_placements(path : ::String, call : Syntax::Call, version_position : Int32 = 5) : Array(Tuple(::String, ::String?))?
      return unless certain?(path, call, call.receiver)
      _, version = mount_options(path, call, version_position: version_position) || return
      site = {path, call.row} unless owner_of(path, call.receiver, call.scope).try(&.[1])
      routers(path, call.receiver, call.scope, call.row).try &.map do |router|
        prefix, inherited = placement(router, (site if router.file == path)) || return
        {prefix || "", version || inherited}
      end.uniq!
    end

    # The same for any other route of a blueprint in a group, which other groups
    # and a mount may prefix further. Nil when the flat tables have to do.
    private def grouped_placements(route : Route) : Array(Tuple(::String, ::String?))?
      base = python_base_path_for(route.file)
      call = route.member || return
      return unless @grouped.includes?(base)
      found = routers(route.file, call.receiver, call.scope, call.row) || return
      return unless found.all? { |router| blueprint_uses(base)[{router.file, router.call.start_byte}]?.try(&.any?(&.kind.==("group"))) }
      registered_placements(route.file, call, call.name.in?("add_route", "add_websocket_route") ? 5 : 99)
    end

    private def emit_route(route : Route) : Nil
      placements = route.registration.try { |call| registered_placements(route.file, call) } || grouped_placements(route)
      return unless route.placed.nil? || route.placed == !placements.nil?
      base = python_base_path_for(route.file)
      key = {base, route.receiver}
      own = @prefixes[{route.file, route.receiver}]? || ""
      params = [] of Param
      callees = [] of Callee
      if row = route.handler
        function = @syntax[route.handler_file].function_rows[row]? || return
        source = source_of(route.handler_file)
        lines = lines_of(route.handler_file)
        handler = handler_at(lines, row, route.handler_file)
        params = Noir::PythonRequestFields.extract(function.body, "request", REQUEST_FIELDS).map { |name, type| Param.new(name, "", type) }
        callees = build_callees_from(function.body, function.body_row, route.handler_file, definition_base_path: base, source: source)
      end
      placements ||= (@mounts[key]? || [""]).map do |mount|
        {Helper.normalized_join(@groups[key]? || "", Helper.normalized_join(mount, own)), route.version || @versions[key]?}
      end
      placements.each do |prefix, version|
        prefix = Helper.normalized_join("/v#{version}", prefix) if version
        url = Helper.normalized_join(prefix, route.uri)
        url = route.handler ? Noir::URLPath.normalize(url, Noir::URLPath::ANGLE_NAME_TYPED, rooted: false) : static_route_path(url)
        route.methods.each do |method|
          endpoint = Endpoint.new(url, method, get_filtered_params(method, params.dup), Details.new(PathInfo.new(route.file, route.row + 1)))
          endpoint.protocol = "ws" if route.websocket
          endpoint.handler = handler
          callees.each { |callee| endpoint.push_callee(callee) }
          result << endpoint
        end
      end
    end

    private def static_route_path(path : ::String) : ::String
      normalized = Helper.normalize_path(path).rchop("/")
      "#{normalized}/*"
    end
  end
end
