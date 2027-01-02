require "./js_handler_resolver"
require "./js_lexical_source"
require "./js_route_extractor"
require "../utils/path_scope"

module Noir
  # Reads the table given to NestJS's `RouterModule.register`, following names
  # to where they are declared: `const` bindings, imports under any name,
  # barrels, default and namespace exports.
  #
  # All or nothing: each part must be a literal, and every mention of its
  # names in the project an import, an export or a spot the table was read
  # from. Anything else could rewrite it.
  class NestRouteTable
    # A module class and its full path, nil for a runtime value.
    record Mount, file : String, name : String, path : String? = nil

    private record Value, source : JSLexicalSource, at : Int32, text : String
    # A name passed on from `target` (nil: outside the scan). A foreign `*` is
    # the whole module; a local one keeps the names, an empty one is unknown.
    private record Link, export : Bool, foreign : String, local : String, target : String?
    private alias Site = Tuple(String, String)
    # `default`: the class exported as such, empty for a value. `listed`: the
    # names of `export { a as b }`, b => a.
    private record Exports, default : String?, declared : Set(String), listed : Hash(String, String), passed : Hash(String, Link), stars : Array(Link)

    LINK    = /\b(import|export)\b\s*(type\s+)?(?:([\w$]+)\s*,?\s*)?(?:\*\s*(?:as\s+([\w$]+)\s*)?|\{([^{}]*)\}\s*)?\bfrom\s*['"]([^'"]+)['"]|\b(?:require|import)\s*\(\s*['"]([^'"]+)['"]/
    DEFAULT = /(?<![\w$.])export\s+default\s+(?:(?:abstract\s+)?class\s+([\w$]+))?/
    CLAUSE  = /\bexport\s*\{([^{}]*)\}(?!\s*from\b)/
    EXPORT  = /\bexport\s+(?:(?:declare|abstract|async)\s+)*(?:const|let|var|class|enum|namespace|function\b\s*\*?)\s*(?<![\w$])([A-Za-z_$][\w$]*)/
    NAME    = /\A([A-Za-z_$][\w$]*)(?:\.([A-Za-z_$][\w$]*))?\z/

    @sources = {} of String => JSLexicalSource
    @links = {} of String => Array(Link)
    @exported = {} of String => Exports
    @sites = {} of Site => Site?
    @importers : Hash(String, Array(Site))?
    @caller = ""
    @spots = Set(Tuple(String, Int32)).new
    @values = Set(Tuple(String, Int32)).new
    @bound = [] of Tuple(JSLexicalSource, String, JSLexicalSource::Declaration?, String?)
    @exports = [] of Site
    @classes = Set(Tuple(String, Int32)).new
    @read_classes = Set(Tuple(String, Int32)).new
    @unread = false
    @doubtful = {} of String => Bool

    # `module` tells whether a file declares a module class of that name.
    def initialize(@files : Array(String), @read : String -> String, @module : String, String -> Bool)
    end

    # The mounts of the argument list opening at byte `open` of `file`.
    def mounts(file : String, open : Int32) : Array(Mount)?
      @caller = file
      {@spots, @values, @bound, @exports, @classes}.each(&.clear)
      args = source(file).items(open)
      entries = entries(source(file), *args[0]) if args.size == 1
      found = {} of Site => Mount
      if entries && flatten(entries, "", found, 0) && kept?
        @read_classes.concat(@classes)
        return found.values
      end
      @unread = true
      nil
    rescue
      @unread = true
      nil
    end

    # Whether a table that was not read may mount the class too: some code
    # uses it other than by importing it, listing it in a module's `imports`
    # or `exports`, or writing it in a table that was read. Call it once every
    # table has been through `mounts`.
    def doubtful?(name : String) : Bool
      return false unless @unread
      @doubtful.fetch(name) { @doubtful[name] = @files.any? { |file| @read.call(file).includes?(name) && loose?(source(file), name) } }
    end

    # The apps of the scan, each as the module classes reached from the one
    # given to `NestFactory.create` through the `imports` lists.
    def apps(files : Array(String)) : Array(Set(Site))
      files.flat_map do |file|
        next [] of Set(Site) unless @read.call(file).includes?("NestFactory")
        source = source(file)
        source.bare.scan(/\bNestFactory\s*\.\s*create\s*(?:<[^()]*>\s*)?\(/).compact_map do |call|
          first = source.items(call.byte_end(0) - 1)[0]? || next
          root = module_of(source, *first) || next
          Set(Site).new.tap { |app| reach(root, app) }
        end
      end
    end

    private def reach(mod : Mount, app : Set(Site))
      return unless @module.call(mod.file, mod.name) && app.add?({PathScope.expand(mod.file), mod.name})
      source = source(mod.file)
      at = source.declarations(mod.name).find(&.keyword.==("class")).try(&.at) || return
      # The decorator right before the class.
      open = source.bare.byte_slice(0, at).scan(/@Module\s*\(/).last?.try(&.byte_end(0).-(1)) || return
      source.items(source.items(open)[0]?.try(&.[0]) || return).each do |from, to|
        list = source.code.byte_slice(from, to - from).match(/\Aimports\s*:\s*(?=\[)/) || next
        reach_list(source, from + list.byte_end(0), app)
      end
    end

    # Of `X.forRoot()` and `forwardRef(() => X)`, `X` is reached: a dynamic
    # module adds to its decorator. Of any other element only the files its
    # names come from are told.
    private def reach_list(source : JSLexicalSource, open : Int32, app : Set(Site), hops : Int32 = 0)
      return if hops > 4
      source.items(open).each do |from, to|
        from += source.code.byte_slice(from, to - from).match(/\A\.\.\.\s*/).try(&.byte_end(0)) || 0
        @values.clear
        if found = module_of(source, from, to)
          reach(found, app)
        elsif (list = value(source, from, to)) && list.text.starts_with?('[')
          reach_list(list.source, list.at, app, hops + 1)
        else
          text = source.bare.byte_slice(from, to - from)
          if named = text.match(/\A(?:forwardRef\s*\(\s*\(\s*\)\s*=>\s*)?([A-Za-z_$][\w$]*)\s*(?:\.\s*\w+\s*\(|\)\z)/)
            module_of(source, from + named.byte_begin(1), from + named.byte_end(1)).try { |klass| reach(klass, app) }
          end
          text.scan(/[A-Za-z_$][\w$]*/) do |m|
            import_of(source, m[0]).try { |link| link.target.try { |target| app << {PathScope.expand(site(target, link.foreign).try(&.[0]) || target), ""} } }
          end
        end
      end
    end

    private def loose?(source : JSLexicalSource, name : String) : Bool
      bare = source.bare
      return true if links(source).any? { |link| link.foreign == name && link.local != name }
      source.mentions(name, {-1, bare.bytesize}).any? do |at, _|
        next false if @read_classes.includes?({PathScope.expand(source.file), at})
        open = source.enclosing(at)[0]
        before = bare.byte_slice({at - 80, 0}.max, {at, 80}.min).scrub
        next false if before.matches?(/\bclass\s+\z|\bimport\s+(?:type\s+)?\z/)
        next true if open < 0
        head = bare.byte_slice({open - 80, 0}.max, {open, 80}.min).scrub
        !(bare.byte_at(open) == '['.ord ? head.matches?(/\b(?:imports|exports)\s*:\s*\z/) : head.matches?(/\b(?:import|export)\s*(?:type\s+)?(?:[\w$]+\s*,\s*)?\z/))
      end
    end

    # As Nest flattens a table: an entry, the classes in its `children`, then
    # its nested entries. The last mount of a module wins.
    private def flatten(entries : Array(Value | Mount), parent : String?, found : Hash(Site, Mount), depth : Int32) : Bool
      return false if depth > 6
      entries.each do |entry|
        next if entry.is_a?(Mount)
        props = props(entry) || return false
        path = value(entry.source, *(props["path"]? || return false)).try { |value| value.text[1...-1] if value.text.matches?(/\A['"`]/) }
        return false if path == ""
        full = parent && path && "#{parent.rstrip('/')}/#{path.strip('/')}"
        children = (span = props["children"]?) ? entries(entry.source, *span) || return false : [] of Value | Mount
        own = (span = props["module"]?) ? module_of(entry.source, *span) || return false : nil
        ([own] + children).each do |mod|
          found[{PathScope.expand(mod.file), mod.name}] = mod.copy_with(path: full) if mod.is_a?(Mount)
        end
        return false unless flatten(children, full, found, depth + 1)
      end
      true
    end

    # The route objects and module classes of an array, spreads expanded.
    private def entries(source : JSLexicalSource, from : Int32, to : Int32) : Array(Value | Mount)?
      table = value(source, from, to)
      return unless table && table.text.starts_with?('[')
      entries = [] of Value | Mount
      table.source.items(table.at).each do |start, stop|
        if spread = table.source.code.byte_slice(start, stop - start).match(/\A\.\.\.\s*/)
          entries.concat(entries(table.source, start + spread.byte_end(0), stop) || return)
        else
          entry = module_of(table.source, start, stop) || value(table.source, start, stop)
          return unless entry && (entry.is_a?(Mount) || entry.text.starts_with?('{'))
          entries << entry
        end
      end
      entries
    end

    # A module class of the scan, or one of a package, which has no routes here.
    private def module_of(source : JSLexicalSource, from : Int32, to : Int32) : Mount?
      name = source.code.byte_slice(from, to - from)
      return unless name.matches?(/\A[A-Za-z_$][\w$]*\z/)
      @classes << {PathScope.expand(source.file), from}
      return Mount.new(source.file, name) if @module.call(source.file, name)
      return if source.declaration(name, from) || !(link = import_of(source, name))
      target = link.target || return Mount.new(source.file, name)
      site(target, link.foreign).try { |found| Mount.new(*found) if @module.call(*found) }
    end

    # The properties of a route object: nil unless each is a plain
    # `key: value` or shorthand, written once.
    private def props(entry : Value) : Hash(String, JSLexicalSource::Span)?
      props = {} of String => JSLexicalSource::Span
      entry.source.items(entry.at).each do |from, to|
        key = entry.source.code.byte_slice(from, to - from).match(/\A(?:(['"]?)([\w$]+)\1\s*:\s*|([\w$]+)\z)/) || return
        name = key[2]? || key[3]
        return if props.has_key?(name)
        props[name] = {key[3]? ? from : from + key.byte_end(0), to}
      end
      props
    end

    # The literal an expression stands for, in the module that writes it.
    private def value(source : JSLexicalSource, from : Int32, to : Int32, hops : Int32 = 0) : Value?
      return if hops > 8
      text = source.code.byte_slice(from, to - from)
      if close = source.closes[from]?
        # Nest writes the joined path back into an entry, so none is read twice.
        return (Value.new(source, from, text) if close == to - 1 && @values.add?({source.file, from}))
      end
      return Value.new(source, from, text) if text.matches?(/\A(['"`])[^'"`$\\\n]*\1\z/)
      name = text.match(NAME) || return
      member = name[2]?
      @spots << {PathScope.expand(source.file), from}
      if own = source.declaration(name[1], from)
        return (declared(source, name[1], own, hops) unless member)
      end
      link = import_of(source, name[1]) || return
      return if (link.foreign == "*") == member.nil?
      found = link.target.try { |target| site(target, member || link.foreign) } || return
      @bound << {source, name[1], nil, member} if source.file == @caller
      target = source(found[0])
      if found[1] == "default"
        @exports << found
        return target.bare.match(DEFAULT).try { |m| initial(target, m.byte_end(0), hops) }
      end
      target.declaration(found[1], -1).try { |decl| declared(target, found[1], decl, hops) }
    end

    private def declared(source : JSLexicalSource, name : String, own : JSLexicalSource::Declaration, hops : Int32) : Value?
      return unless own.keyword == "const" && (from = source.initializer(own.at + name.bytesize))
      value = initial(source, from, hops) || return
      # A string cannot be written to, only hidden by a parameter of the caller.
      if source.file == @caller || value.text.starts_with?(/[\[{]/)
        @bound << {source, name, own, nil}
        exported_names(source, name).each { |exported| @exports << {source.file, exported} } if own.scope[0] < 0
      end
      value
    end

    # The value at `from`, when it is all there is up to the statement's end.
    private def initial(source : JSLexicalSource, from : Int32, hops : Int32) : Value?
      to = source.closes[from]?.try(&.+(1)) ||
           /\G(?:(['"`])[^'"`$\\\n]*\1|[A-Za-z_$][\w$]*(?:\.[A-Za-z_$][\w$]*)?)/.match_at_byte_index(source.code, from).try(&.byte_end(0)) || return
      value(source, from, to, hops + 1) if JSLexicalSource::STATEMENT_END.matches_at_byte_index?(source.bare, to)
    end

    # Where the export `name` of `file` is declared, through re-exports. Two
    # modules offering it, or a star from outside the scan, leave it open.
    private def site(file : String, name : String) : Site?
      @sites.fetch({file, name}) do |key|
        @sites[key] = sites(file, name, 0).try { |found| found[0] if found.size == 1 }
      end
    end

    private def sites(file : String, name : String, hops : Int32) : Array(Site)?
      return if hops > 4
      exports = exports(file)
      if name == "default" && (klass = exports.default)
        return [{file, klass.presence || name}]
      end
      return [{file, name}] if exports.declared.includes?(name)
      if local = exports.listed[name]?
        link = import_of(source(file), local) || return [{file, local}]
      end
      if link ||= exports.passed[name]?
        return link.foreign == "*" ? nil : link.target.try { |target| sites(target, link.foreign, hops + 1) }
      end
      stars = [] of Site
      return stars if name == "default"
      exports.stars.each do |star|
        stars.concat(star.target.try { |target| sites(target, name, hops + 1) } || return)
      end
      stars.uniq!
    end

    private def exports(file : String) : Exports
      @exported[file] ||= begin
        bare = source(file).bare
        listed = bare.scan(CLAUSE).flat_map { |m| pairs(m[1]) }.reverse!.to_h { |local, name| {name, local} }
        stars, passed = links(source(file)).select(&.export).partition(&.local.==("*"))
        Exports.new(bare.match(DEFAULT).try { |m| m[1]? || "" }, bare.scan(EXPORT).map(&.[1]).to_set, listed, passed.reverse!.to_h { |link| {link.local, link} }, stars)
      end
    end

    # Whether the names the table was read through are only ever imported,
    # exported or read by it, here and in every file that imports them.
    private def kept? : Bool
      return false unless @bound.all? { |bound| untouched?(*bound) }
      seen = Set(Site).new
      while found = @exports.pop?
        file, name = PathScope.expand(found[0]), found[1]
        next unless seen.add?({file, name})
        (importers[file]?.try(&.map(&.[1]).uniq!) || next).each do |path|
          source = source(path)
          links(source).each do |link|
            whole = link.foreign == "*"
            next unless (whole || link.foreign == name) && link.target.try { |target| PathScope.expand(target) } == file
            if link.export && (!whole || link.local == "*")
              @exports << {path, whole ? name : link.local}
            else
              return false if link.export || link.local.empty? || !untouched?(source, link.local, nil, (name if whole))
              exported_names(source, link.local).each { |exported| @exports << {path, exported} }
            end
          end
        end
      end
      true
    end

    # `member`: of the namespace `name`, only that one matters.
    private def untouched?(source : JSLexicalSource, name : String, own : JSLexicalSource::Declaration?, member : String?) : Bool
      bare = source.bare
      source.mentions(name, own.try(&.scope) || {-1, bare.bytesize}).all? do |at, stop|
        next true if at == own.try(&.at) || @spots.includes?({PathScope.expand(source.file), at})
        before = bare.byte_slice({at - 80, 0}.max, {at, 80}.min).scrub
        next true if before.matches?(/(?<!\.)\.\s*\z|\btypeof\s+\z|\bimport\s+(?:type\s+)?(?:\*\s*as\s+)?\z/)
        next true if before.matches?(/\bexport\s+default\s+\z/) && JSLexicalSource::STATEMENT_END.matches_at_byte_index?(bare, stop)
        next true if member && /\G\s*\.\s*(?!#{Regex.escape(member)}(?![\w$]))[\w$]/.matches_at_byte_index?(bare, stop)
        open = source.enclosing(at)[0]
        # Listing the modules of a table in a decorator writes nothing.
        next true if before.matches?(/\b(?:imports|exports)\s*:\s*\z/) || (before.matches?(/\.\.\.\s*\z/) && open >= 0 && bare.byte_slice({open - 80, 0}.max, {open, 80}.min).scrub.matches?(/\b(?:imports|exports)\s*:\s*\z/))
        next false unless open >= 0 && bare.byte_at(open) == '{'.ord
        next true if bare.byte_slice({open - 80, 0}.max, {open, 80}.min).scrub.matches?(/\b(?:import|export)\s*(?:type\s+)?(?:[\w$]+\s*,\s*)?\z/)
        # A property of the same name.
        before.matches?(/[{,;]\s*\z/) && /\G\s*:/.matches_at_byte_index?(bare, stop)
      end
    end

    private def exported_names(source : JSLexicalSource, name : String) : Array(String)
      names = source.bare.scan(CLAUSE).flat_map { |m| pairs(m[1]).select(&.[0].==(name)).map(&.[1]) }
      names << name if source.bare.matches?(/\bexport\s+const\s+#{Regex.escape(name)}(?![\w$])/)
      names << "default" if source.bare.matches?(/\bexport\s+default\s+#{Regex.escape(name)}(?![\w$])/)
      names
    end

    private def import_of(source : JSLexicalSource, local : String) : Link?
      links(source).find { |link| !link.export && link.local == local }
    end

    private def links(source : JSLexicalSource) : Array(Link)
      @links[source.file] ||= source.code.scan(LINK).flat_map do |m|
        target = JSHandlerResolver.resolve_specifier(source.file, m[6]? || m[7])
        next [Link.new(false, "*", "", target)] unless m[6]?
        next [] of Link if m[2]?
        export = m[1] == "export"
        found = pairs(m[5]? || "").map { |foreign, local| Link.new(export, foreign, local, target) }
        m[3]?.try { |local| found << Link.new(export, "default", local, target) }
        found << Link.new(export, "*", m[4]? || "*", target) if m[4]? || (export && m[5]?.nil?)
        found
      end
    end

    private def pairs(list : String) : Array(Site)
      list.split(',').compact_map(&.match(/\A\s*([\w$]+)(?:\s+as\s+([\w$]+))?\s*\z/)).map { |m| {m[1], m[2]? || m[1]} }
    end

    # Each imported file with the files importing it.
    private def importers : Hash(String, Array(Site))
      @importers ||= @files.flat_map { |path| links(source(path)).compact_map(&.target).map { |target| {PathScope.expand(target), path} } }.group_by(&.[0])
    end

    private def source(file : String) : JSLexicalSource
      @sources[file] ||= JSLexicalSource.new(file, JSRouteExtractor.strip_js_comments(@read.call(file)))
    end
  end
end
