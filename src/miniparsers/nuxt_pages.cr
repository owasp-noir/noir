require "../ext/tree_sitter/tree_sitter"

module Noir
  # Readers for the page table Nuxt builds beside its Nitro server routes:
  # the `pages/` file grammar, `definePageMeta` overrides, `nuxt.config`
  # settings, and `pages:extend` / `extendPages()` callbacks. Takes source
  # text and paths below the pages directory; opens no file.
  #
  # Every reader answers only what the source settles. A value it cannot
  # read is reported as unknown, so the adapter can leave the page out.
  module NuxtPages
    extend self

    private alias TS = Noir::TreeSitter
    private alias Node = LibTreeSitter::TSNode

    EXTENSIONS = [".vue", ".js", ".jsx", ".mjs", ".ts", ".tsx"]
    # Each optional parameter doubles the URLs; past this it is always present.
    MAX_URL_VARIANTS = 16

    # A piece of one URL segment: static text, or `:name`.
    private record Token, text : String, param : Bool = false, optional : Bool = false
    private alias Segment = Array(Token)
    # `key` spells the segments without their `(group)` parts. A file is not
    # `named` when its own name is groups only, as in `(marketing).vue`.
    private record PageFile, key : Array(String), segments : Array(Segment), named : Bool

    # `path` and `aliases` as `definePageMeta` spells them. Not `certain`
    # when an override is there but cannot be read.
    record Meta, path : String? = nil, aliases : Array(String) = [] of String, certain : Bool = true, name : String? = nil do
      # Whether it leaves the page where its file puts it.
      def plain? : Bool
        path.nil? && aliases.empty? && certain
      end
    end

    # A page object handed to `pages.push`, or to `pages.unshift` (`first`),
    # with every path it answers.
    record Push, paths : Array(String), line : Int32, name : String? = nil, first : Bool = false
    # Not `certain` when a callback may also drop or move existing pages.
    record Mutations, pushes : Array(Push), certain : Bool

    # A literal, `:object`, `:unknown`, or nil when the key is absent.
    alias Setting = (String | Bool | Symbol)?

    # What a `nuxt.config` settles. Keys are dotted: `config["app.baseURL"]`.
    class Config
      SETTINGS = ["srcDir", "dir.pages", "dir.modules", "app.baseURL", "future.compatibilityVersion", "ignorePrefix", "router",
                  "pages", "pages.enabled", "pages.pattern", "i18n", "i18n.strategy", "i18n.defaultLocale", "i18n.pages", "i18n.customRoutes"]
      getter settings = {} of String => Setting
      getter lists = {} of String => Array(String)
      # The config itself could not be read, or its `ignore` list.
      property? unknown = false

      def [](key : String) : Setting
        @unknown ? :unknown : @settings[key]?
      end

      def list(key : String) : Array(String)
        @lists[key]? || [] of String
      end
    end

    # ---- page table ----

    # The route names the page files take.
    def page_names(pages : Hash(String, Meta)) : Set(String)
      files = {} of String => PageFile
      pages.each_key { |relative| page_file(relative).try { |file| files[relative] = file } }
      route_names(files.keys.group_by { |relative| files[relative].key }, pages).map(&.[1]).to_set
    end

    # Path below the pages directory → the URLs the page answers. Pages Nuxt
    # ignores, and pages whose URL is not certain, are left out. `taken` are the
    # route names other sources give.
    def table(pages : Hash(String, Meta), taken : Set(String) = Set(String).new) : Hash(String, Array(String))
      files = {} of String => PageFile
      pages.each_key { |relative| page_file(relative).try { |file| files[relative] = file } }
      by_key = files.keys.group_by { |relative| files[relative].key }
      urls = {} of Array(String) => Array(String)?
      # vue-router keeps one route per name, and the others answer 404. Which
      # one is Nuxt's order of files, so none of them is certain.
      route_names(by_key, pages).group_by(&.[1]).each do |name, named|
        named.each { |key, _| urls[key] = nil } if named.size > 1 || taken.includes?(name)
      end
      result = {} of String => Array(String)
      files.each do |relative, file|
        # Nothing here tells which URL, if any, a file without a name answers.
        next unless file.named
        page_urls(file.key, by_key, files, pages, urls).try { |found| result[relative] = found }
      end
      result
    end

    # Each page's route name: its own, or its path joined by `-`. A page whose
    # `index` child answers for it has none.
    private def route_names(by_key, pages) : Array({Array(String), String})
      by_key.compact_map do |key, same|
        next if key.empty? || by_key.has_key?(key + ["index"])
        parts = key.size > 1 && key.last == "index" ? key[0...-1] : key
        {key, same.compact_map { |relative| pages[relative].name }.first? || parts.join('-').gsub(/\[\.{3}|[\[\]]/, "")}
      end
    end

    # A page below another page's own name (`parent.vue`, `parent/child.vue`)
    # is its child route and moves with the parent's path and aliases.
    private def page_urls(key, by_key, files, pages, memo) : Array(String)?
      memo.fetch(key) do
        same = by_key[key]
        # Two groups hold this page and Nuxt keeps one, or its file has no name:
        # only the URL its path spells is certain.
        next memo[key] = nil if (same.size > 1 || !files[same[0]].named) && !same.all? { |relative| pages[relative].plain? }
        meta, segments = pages[same[0]], files[same[0]].segments
        next memo[key] = nil unless meta.certain

        own = if path = meta.path
                router_urls(path)
              elsif parent = (1...key.size).reverse_each.find { |size| by_key.has_key?(key.first(size)) && !key[size - 1].includes?("...") }
                rest = expand(segments[parent..])
                page_urls(key.first(parent), by_key, files, pages, memo).try &.flat_map do |prefix|
                  rest.map { |url| url == "/" ? prefix : prefix.rstrip('/') + url }
                end
              elsif key.size == 1 || key[0] != "index"
                expand(segments)
              end
        memo[key] = own.try { |found| (found + meta.aliases.flat_map { |name| router_urls(name) || [] of String }).uniq }
      end
    end

    private def page_file(relative : String) : PageFile?
      stem = relative.rchop(EXTENSIONS.find { |ext| relative.ends_with?(ext) } || return)
      return if relative.matches?(/\.(?:(?:spec|test|stories)\.m?[jt]sx?|d\.ts)\z/)
      stem = stem.sub(/\.(?:client|server)\z/, "")
      key = [] of String
      segments = [] of Segment
      parts = stem.split('/')
      named = false
      parts.each_with_index do |part, index|
        # The default ignore pattern is `-*.*`: a file, or a directory with a dot.
        return if part.empty? || part.starts_with?('.') || (part.starts_with?('-') && (index == parts.size - 1 || part.includes?('.')))
        tokens = parse_segment(part) || return
        next unless named = !tokens.empty?
        # `index` adds nothing to the URL, as a file or as the directory of its
        # child pages. A parameter of that name is read as one by Nuxt.
        if tokens.map(&.text.lchop(':')).join == "index"
          return if tokens[0].param
          key << "index"
          segments << Segment.new
          next
        end
        key << part.gsub(/\([^()]*\)/, "")
        segments << tokens
      end
      PageFile.new(key, segments, named)
    end

    # `users-[group]`, `[[optional]]`, `[...all]`, `(group)`. Empty for a
    # segment of groups only; nil for a name Nuxt rejects.
    private def parse_segment(segment : String) : Segment?
      tokens = Segment.new
      rest = segment
      until rest.empty?
        if match = rest.match(/\A(?:\[\[(\.{3})?([^\[\]]+)\]\]|\[(?:\.{3})?([^\[\]]+)\])/)
          name = (match[2]? || match[3]).gsub(/[^A-Za-z0-9_.]/, "")
          return if name.empty? || name.includes?('.')
          tokens << Token.new(":#{name}", true, !match[2]?.nil? && match[1]?.nil?)
        elsif match = rest.match(/\A[^\[\](]+/)
          return if match[0].matches?(/[:?#%*{}\\]/)
          tokens << Token.new(match[0])
        elsif !(match = rest.match(/\A\([^()]*\w[^()]*\)/))
          return
        end
        rest = match.post_match
      end
      tokens
    end

    # vue-router's own path syntax, as `definePageMeta` and `extendPages` take
    # it: `/item/:sku(\\d+)`, `/:lang?/deals`, `/docs/:rest(.*)*`.
    def router_urls(path : String) : Array(String)?
      return unless path.starts_with?('/')
      segments = [] of Segment
      rest = path
      until rest.empty?
        if match = rest.match(/\A\//)
          segments << Segment.new
        elsif match = rest.match(/\A:([A-Za-z0-9_]+)(\((?:[^()\\]|\\.|(?2))*\))?([?*+])?/)
          segments.last << Token.new(":#{match[1]}", true, match[3]? == "?")
        elsif match = rest.match(/\A[^\/:()\[\]{}*?+#\\]+/)
          segments.last << Token.new(match[0])
        else
          return
        end
        rest = match.post_match
      end
      expand(segments)
    end

    # `:left` before `-vs-` reads as a parameter `left-vs`, and before `x` as
    # `leftx`. Braces keep the name apart from the text after it.
    private def spelled(segment : Segment) : Segment
      return segment unless segment.each_cons_pair.any? { |left, right| left.param && right.text.matches?(/\A-?\w/) }
      segment.map { |token| token.param ? token.copy_with(text: "{#{token.text.lchop(':')}}") : token }
    end

    private def expand(segments : Array(Segment)) : Array(String)
      # A URL, and whether it just left out an optional segment: with two in a
      # row the value given goes to the first, so the second is absent too.
      urls = [{"", false}]
      segments.each do |segment|
        next if segment.empty?
        texts = [""]
        spelled(segment).each do |token|
          longer = texts.map { |text| text + token.text }
          texts = token.optional && texts.size * urls.size < MAX_URL_VARIANTS ? texts + longer : longer
        end
        urls = texts.flat_map do |text|
          next urls.map { |url, _| {url, true} } if text.empty?
          urls.reject { |_, left_out| left_out && texts.includes?("") }.map { |url, _| {"#{url}/#{text}", false} }
        end
      end
      urls.map { |url, _| url.empty? ? "/" : url }.uniq!
    end

    # ---- sources ----

    def page_meta(source : String, path : String) : Meta
      return Meta.new unless source.includes?("definePageMeta")
      if path.ends_with?(".vue")
        path += source.matches?(/<script\b[^>]*\blang=["'][jt]sx["']/) ? ".tsx" : ".ts"
        source = vue_scripts(source)
      end
      with_script(source, path, whole: false) do |script|
        calls = [] of Node
        TS.walk(script.root) { |node| calls << node if script.callee?(node, "definePageMeta") }
        next Meta.new(certain: !TS.node_has_error?(script.root)) if calls.empty?
        object = script.argument(calls[0], 0)
        next Meta.new(certain: false) unless calls.size == 1 && object && script.type(object) == "object"
        next Meta.new(certain: false) if TS.node_has_error?(object)
        node, known = script.property(object, "path")
        value = node.try { |found| script.string(found) }
        aliases = script.property(object, "alias")[0].try { |found| script.strings(found)[0] } || [] of String
        name = script.property(object, "name")[0].try { |found| script.string(found) }
        Meta.new(value, aliases, known && (node.nil? || value.try(&.starts_with?('/')) || false), name)
      end || Meta.new(certain: false)
    end

    def config(source : String, path : String) : Config
      config = Config.new
      with_script(source, path) do |script|
        object = script.config_object
        next config.unknown = true unless object
        Config::SETTINGS.each { |key| config.settings[key] = script.setting(object, key.split('.')) }
        {"extends", "modules", "buildModules", "ignore"}.each do |key|
          config.lists[key] = script.environments(object).flat_map do |options|
            node, known = script.property(options, key)
            values, complete = node ? script.strings(node) : {[] of String, known}
            config.unknown = true if key == "ignore" && !complete
            values
          end
        end
        config.unknown = true if script.environments(object).any? { |options| script.type(options) != "object" }
        true
      end || (config.unknown = true)
      config
    end

    # The block reads the `definePageMeta` of a pushed page's own component,
    # given its `file` as spelled: a `path` there replaces the pushed one.
    def mutations(source : String, path : String, &component : String -> Meta) : Mutations
      return Mutations.new([] of Push, true) unless source.matches?(/pages:(?:extend|resolved)|\bextendPages\b/)
      with_script(source, path) { |script| PageHooks.new(script, component).read } || Mutations.new([] of Push, false)
    end

    # nil for a module that does not parse, unless the reader checks the part
    # it needs (`whole: false`).
    private def with_script(source : String, path : String, whole : Bool = true, & : Script -> T) : T? forall T
      result = nil.as(T?)
      TS.parse_js_family(source, path) { |root| result = yield Script.new(source, root) unless whole && TS.node_has_error?(root) }
      result
    rescue
      nil
    end

    # The `<script>` bodies of a component, as one module.
    private def vue_scripts(source : String) : String
      source.gsub(/<!--.*?-->/m, "").scan(/<script\b(?:"[^"]*"|'[^']*'|[^'">])*>(.*?)<\/script\s*>/m).join("\n;", &.[1])
    end

    # One parsed module, with names resolved through their enclosing scopes.
    private class Script
      FUNCTIONS  = {"arrow_function", "function_expression", "function", "function_declaration", "method_definition"}
      DEFINES    = {"defineNuxtModule", "defineNuxtConfig"}
      MAX_LOOKUP = 8

      # A page added in development only is not in a production build.
      DEVELOPMENT_RE = /(?:\.options\.dev|\bimport\.meta\.dev|\bprocess\.dev)\z/

      getter root : Node

      def initialize(@source : String, @root : Node)
        @declared = {} of {Void*, String} => Node?
        @exits = {} of Void* => UInt32
        @used = {} of {Void*, Void*, String?} => Bool?
      end

      def type(node : Node) : String
        TS.node_type(node)
      end

      def text(node : Node) : String
        TS.node_text(node, @source)
      end

      def callee?(node : Node, name : String) : Bool
        type(node) == "call_expression" && TS.field(node, "function").try { |callee| type(callee) == "identifier" && text(callee) == name } || false
      end

      def argument(call : Node, index : Int32) : Node?
        arguments = TS.field(call, "arguments") || return
        TS.each_named_arg(arguments) do |node|
          return TS.unwrap_expression(node) if index == 0
          index -= 1
        end
        nil
      end

      # `export default {…}`, `defineNuxtConfig({…})`, `defineNuxtModule({…})`
      # or `module.exports = {…}`.
      def config_object : Node?
        TS.each_named_arg(@root) do |statement|
          value = TS.field(statement, "value") if type(statement) == "export_statement"
          if type(statement) == "expression_statement" && (assignment = TS.first_named_arg(statement)) && type(assignment) == "assignment_expression"
            value = TS.field(assignment, "right") if TS.field(assignment, "left").try { |left| text(left) } == "module.exports"
          end
          next unless value
          value = constant(value)
          value = argument(value, 0).try { |object| constant(object) } if DEFINES.any? { |name| callee?(value, name) }
          return value if value && type(value) == "object"
        end
        nil
      end

      # The declaration `use` refers to, innermost scope first: a declarator,
      # an import specifier, a function, or the scope that binds the name in
      # some other way.
      def declaration(use : Node) : Node?
        name = text(use)
        scope = TS.parent(use)
        while scope
          parameters = TS.field(scope, "parameters") || TS.field(scope, "parameter")
          return scope if parameters && binds?(parameters, name)
          case type(scope)
          when "program", "statement_block", "switch_case"
            found = @declared.put_if_absent({scope.id, name}) { declared_in(scope, name) }
            return found if found
          when "for_in_statement", "for_statement"
            head = TS.field(scope, "left") || TS.field(scope, "initializer")
            return scope if head && binds?(head, name)
          end
          scope = TS.parent(scope)
        end
      end

      private def declared_in(scope : Node, name : String) : Node?
        TS.each_named_arg(scope) { |statement| declared(statement, name).try { |found| return found } }
        nil
      end

      private def declared(statement : Node, name : String) : Node?
        statement = TS.field(statement, "declaration") || statement if type(statement) == "export_statement"
        case type(statement)
        when "lexical_declaration", "variable_declaration"
          TS.each_named_arg(statement) { |item| return item if TS.field(item, "name").try { |bound| binds?(bound, name) } }
        when "function_declaration", "generator_function_declaration", "class_declaration"
          statement if TS.field(statement, "name").try { |bound| text(bound) } == name
        when "import_statement"
          found = nil.as(Node?)
          TS.walk(statement) do |item|
            next unless type(item) == "import_specifier"
            found ||= item if (TS.field(item, "alias") || TS.field(item, "name")).try { |bound| text(bound) } == name
          end
          found || (statement if binds?(statement, name))
        end
      end

      private def binds?(pattern : Node, name : String) : Bool
        found = false
        TS.walk(pattern) { |node| found ||= type(node).in?("identifier", "shorthand_property_identifier_pattern") && text(node) == name }
        found
      end

      # Looks through a name to the `const` value it holds.
      private def constant(node : Node) : Node
        MAX_LOOKUP.times do
          node = TS.unwrap_expression(node)
          break unless type(node).in?("identifier", "shorthand_property_identifier")
          found = declaration(node)
          break unless found && type(found) == "variable_declarator" && TS.field(found, "name").try { |name| type(name) } == "identifier"
          break unless TS.parent(found).try { |parent| TS.field(parent, "kind") }.try { |kind| text(kind) } == "const"
          node = TS.field(found, "value") || break
        end
        node
      end

      # A literal, or a template or `+` made only of values this can read.
      def string(node : Node, depth : Int32 = 0) : String?
        return if depth > MAX_LOOKUP
        node = constant(node)
        case type(node)
        when "string", "template_string"
          String.build do |io|
            TS.each_named_child(node) do |part|
              case type(part)
              when "string_fragment"       then io << text(part)
              when "escape_sequence"       then io << TS.unescape(text(part))
              when "template_substitution" then io << (TS.first_named_arg(part).try { |value| string(value, depth + 1) } || return)
              end
            end
          end
        when "binary_expression"
          return unless TS.field(node, "operator").try { |sign| text(sign) } == "+"
          sides = {"left", "right"}.map { |side| TS.field(node, side).try { |value| string(value, depth + 1) } || return }
          sides.join
        end
      end

      # A string, or the strings of an array; `['module', options]` counts by
      # its name. Second: whether every element was read.
      def strings(node : Node) : {Array(String), Bool}
        node = constant(node)
        return {[string(node)].compact, !string(node).nil?} unless type(node) == "array"
        complete = true
        values = [] of String
        TS.each_named_arg(node) do |item|
          item = TS.first_named_arg(item) || item if type(item) == "array"
          value = string(item)
          value ? values << value : (complete = false)
        end
        {values, complete}
      end

      # The last value given to `key`, and whether nothing after it (a spread,
      # a computed key) may replace it.
      def property(object : Node, key : String) : {Node?, Bool}
        found, known = nil.as(Node?), true
        TS.each_named_arg(object) do |member|
          case type(member)
          when "pair", "method_definition"
            name = TS.field(member, "key") || TS.field(member, "name") || next
            if type(name) == "computed_property_name"
              found, known = nil, false
            elsif (type(name) == "string" ? string(name) : text(name)) == key
              found, known = TS.field(member, "value") || member, true
            end
          when "shorthand_property_identifier"
            found, known = member, true if text(member) == key
          else
            found, known = nil, false
          end
        end
        {found, known}
      end

      def dig(object : Node, keys : Array(String)) : {Node?, Bool}
        found, known = property(object, keys[0])
        return {found, known} if keys.size == 1 || found.nil?
        inner = constant(found)
        return dig(inner, keys[1..]) if type(inner) == "object"
        {nil, type(inner).in?("true", "false", "string")}
      end

      # The options a production build merges, strongest first: those of its
      # `$env.production` and `$production` blocks, then the shared ones.
      def environments(object : Node) : Array(Node)
        blocks = [["$env", "production"], ["$production"]].compact_map { |keys| dig(object, keys)[0] }
        blocks.map { |block| constant(block) } << object
      end

      def setting(object : Node, keys : Array(String)) : Setting
        environments(object).each do |options|
          value = own_setting(options, keys)
          return value unless value.nil?
        end
        nil
      end

      private def own_setting(object : Node, keys : Array(String)) : Setting
        node, known = dig(object, keys)
        return known ? nil : :unknown unless node
        node = constant(node)
        case type(node)
        when "true"   then true
        when "false"  then false
        when "object" then :object
        when "number" then text(node)
        else               string(node) || :unknown
        end
      end

      def function(node : Node) : Node?
        node = constant(node)
        node = declaration(node) || node if type(node) == "identifier"
        node if FUNCTIONS.includes?(type(node))
      end

      # The path a `file` holds, through names and the calls around it:
      # `resolve(dir, './page.vue')`, `fileURLToPath(new URL(…))`. Starts with
      # `~/` when only its end is known, and is nil when that is not either.
      def file_path(node : Node, depth : Int32 = 0) : String?
        return if depth > MAX_LOOKUP
        node = constant(node)
        case type(node)
        when "await_expression"
          TS.first_named_arg(node).try { |value| file_path(value, depth + 1) }
        when "call_expression", "new_expression"
          callee = TS.field(node, "function").try { |name| TS.field(name, "object") }
          return if callee && type(constant(callee)).in?("string", "template_string", "array")
          path, whole = nil.as(String?), true
          TS.each_named_arg(TS.field(node, "arguments") || return) do |item|
            next if text(item).matches?(/\A(?:import\.meta\.(?:url|dirname|filename)|__dirname|__filename)\z/)
            next whole = false if type(item) == "object"
            part = file_path(item, depth + 1)
            whole = false unless part
            path = part && path ? "#{path.rstrip('/')}/#{part}" : part
          end
          path.try { |found| whole || found.starts_with?("~/") ? found : "~/#{found}" }
        else
          string(node, depth).presence
        end
      end

      # Whether the code at `node` runs when `within` does: not in a branch a
      # literal turns off, nor in a function nothing uses. nil when this module
      # does not tell, as for a function it exports. `value` marks a function
      # that is only handed on so far, not called.
      def runs?(node : Node, within : Node, value : Bool = false, seen = Set({Void*, String?}).new) : Bool?
        member = nil.as(String?)
        until node.id == within.id
          value ||= FUNCTIONS.includes?(type(node))
          parent = TS.parent(node) || return
          return false if skipped?(node, parent)
          case type(parent)
          when "call_expression"
            value = false if TS.field(parent, "function").try(&.id) == node.id
          when "arguments"
            # Any other call is taken to invoke the callback it is given.
            call = TS.parent(parent)
            value = false unless call && DEFINES.any? { |name| callee?(call, name) }
          when "export_statement"
            return true if text(parent).matches?(/\Aexport\s+default\b/)
            return used?(node, within, seen) if type(node) == "function_declaration"
          when "export_specifier"
            return TS.field(parent, "alias").try { |name| text(name) } == "default" || nil
          when "object"
            member = text(TS.field(node, "key") || TS.field(node, "name") || node) if value
          when "variable_declarator"
            return used?(parent, within, seen, member) if value
          when "assignment_expression"
            return TS.field(parent, "left").try { |left| text(left) } == "module.exports" || nil if value
          when "return_statement", "class_body", "member_expression", .in?(FUNCTIONS)
            return if value
          else
            return used?(node, within, seen) if type(node) == "function_declaration"
          end
          node = parent
        end
        true
      end

      # Whether some use of the name `owner` declares runs: of its `member`, for
      # a function kept in an object.
      private def used?(owner : Node, within : Node, seen : Set({Void*, String?}), member : String? = nil) : Bool?
        key = {owner.id, within.id, member}
        return @used[key] if @used.has_key?(key)
        first = seen.empty?
        return false unless seen.add?({owner.id, member})
        result = find_use(owner, within, seen, member)
        # What a recursive call leaves out is only known where it started.
        @used[key] = result if first
        result
      end

      private def find_use(owner : Node, within : Node, seen : Set({Void*, String?}), member : String?) : Bool?
        name = TS.field(owner, "name")
        return unless name && type(name) == "identifier"
        statement = type(owner) == "variable_declarator" ? TS.parent(owner) : owner
        exported = statement.try { |found| TS.parent(found) }.try { |outer| type(outer) == "export_statement" }
        result = exported ? nil : false
        TS.walk(@root) do |use|
          next if result || use.id == name.id || !type(use).in?("identifier", "shorthand_property_identifier")
          next unless text(use) == text(name) && declaration(use).try(&.id) == owner.id
          if member && (access = TS.parent(use)) && type(access) == "member_expression"
            next unless TS.field(access, "property").try { |key| text(key) } == member
            use = access
          end
          called = TS.parent(use).try { |call| TS.field(call, "function") }.try(&.id) == use.id
          found = runs?(use, within, !called, seen)
          result = found unless found == false
        end
        result
      end

      private def skipped?(node : Node, parent : Node) : Bool
        case type(parent)
        when "if_statement", "ternary_expression", "while_statement"
          on = truth(TS.field(parent, "condition") || return false)
          return false if on.nil?
          TS.field(parent, on ? "alternative" : (type(parent) == "while_statement" ? "body" : "consequence")).try(&.id) == node.id
        when "binary_expression"
          sign = TS.field(parent, "operator").try { |operator| text(operator) }
          return false unless sign.in?("&&", "||") && TS.field(parent, "right").try(&.id) == node.id
          TS.field(parent, "left").try { |left| truth(left) } == (sign == "||")
        when "program", "statement_block", "switch_case"
          return false if type(node) == "function_declaration"
          LibTreeSitter.ts_node_start_byte(node) > @exits.put_if_absent(parent.id) { exit_of(parent) }
        else
          false
        end
      end

      # Where the first statement that leaves the block starts.
      private def exit_of(block : Node) : UInt32
        TS.each_named_arg(block) { |statement| return LibTreeSitter.ts_node_start_byte(statement) if exits?(statement) }
        UInt32::MAX
      end

      private def exits?(statement : Node) : Bool
        case type(statement)
        when "return_statement", "throw_statement", "break_statement", "continue_statement"
          true
        when "statement_block"
          exit_of(statement) != UInt32::MAX
        when "if_statement"
          return false unless TS.field(statement, "condition").try { |condition| truth(condition) }
          TS.field(statement, "consequence").try { |branch| exits?(branch) } || false
        else
          false
        end
      end

      # `process.env.NODE_ENV === 'production'` in a production build.
      private def production(node : Node) : Bool?
        sign = TS.field(node, "operator").try { |operator| text(operator) }
        return unless sign && sign.in?("===", "==", "!==", "!=")
        sides = {"left", "right"}.map { |side| TS.field(node, side).try { |value| TS.unwrap_expression(value) } || return }
        sides = sides.reverse if text(sides[1]) == "process.env.NODE_ENV"
        return unless text(sides[0]) == "process.env.NODE_ENV"
        value = string(sides[1]) || return
        (value == "production") == sign.starts_with?('=')
      end

      private def truth(node : Node) : Bool?
        node = constant(node)
        case type(node)
        when "true"                       then true
        when "false", "null", "undefined" then false
        when "number"                     then text(node).to_f?.try(&.!=(0))
        when "member_expression"          then text(node).matches?(DEVELOPMENT_RE) ? false : nil
        when "binary_expression"          then production(node)
        when "unary_expression"
          inner = TS.field(node, "argument").try { |value| truth(value) } if text(node).starts_with?('!')
          inner.nil? ? nil : !inner
        end
      end
    end

    # Reads the callbacks that receive the page table.
    private class PageHooks
      KIT = {"@nuxt/kit", "nuxt/kit"}
      # Calls on the page array that leave its pages where they are. The
      # second list hands out the pages themselves.
      KEEPS    = {"push", "unshift", "some", "every", "findIndex", "indexOf", "includes", "sort"}
      ITERATES = {"find", "findLast", "forEach", "map", "flatMap", "filter", "reduce", "concat", "slice", "at", "entries", "values"}
      # What can move or drop a page once the callback holds it.
      REMOVES  = {"splice", "pop", "shift", "assign"}
      MOVES    = {"path", "alias", "children", "redirect", "file", "length"}
      WRAPPERS = {"parenthesized_expression", "as_expression", "satisfies_expression", "non_null_expression"}

      def initialize(@script : Script, @component : String -> Meta)
        @pushes = [] of Push
        @certain = true
        # The names the kit's extendPages is imported under.
        @imported = Set(String).new
        TS.each_named_arg(@script.root) do |statement|
          next unless type(statement) == "import_statement"
          TS.walk(statement) do |item|
            next unless type(item) == "import_specifier" && TS.field(item, "name").try { |name| text(name) } == "extendPages"
            @imported << text(TS.field(item, "alias") || TS.field(item, "name") || item)
          end
        end
      end

      def read : Mutations
        TS.walk(@script.root) { |node| registration(node) if type(node) == "call_expression" }
        if object = @script.config_object
          @script.environments(object).each do |options|
            {"pages:extend", "pages:resolved"}.each do |hook|
              node, known = @script.dig(options, ["hooks", hook])
              @certain = false unless known
              callback(node, hook, true) if node
            end
          end
        end
        Mutations.new(@pushes, @certain)
      end

      private def registration(call : Node) : Nil
        callee = TS.unwrap_expression(TS.field(call, "function") || return)
        imported = type(callee) == "identifier" && @imported.includes?(text(callee)) && kit_import?(callee)
        name = type(callee) == "member_expression" ? property_name(callee) : text(callee)
        return unless imported || name.in?("extendPages", "hook", "hookOnce")
        if !imported && name != "extendPages"
          return unless type(callee) == "member_expression"
          hook = @script.argument(call, 0).try { |value| @script.string(value) }
          return unless hook.in?("pages:extend", "pages:resolved")
        end
        runs = @script.runs?(call, @script.root)
        return if runs == false
        return callback(@script.argument(call, 0), "pages:extend", runs) if imported
        # Some other binding of the name (`require`, a wrapper) may do more.
        return @certain = false if name == "extendPages"
        callback(@script.argument(call, 1), hook, runs)
      end

      private def kit_import?(callee : Node) : Bool
        found = @script.declaration(callee)
        return false unless found && type(found) == "import_specifier" && TS.field(found, "name").try { |name| text(name) } == "extendPages"
        while found && type(found) != "import_statement"
          found = TS.parent(found)
        end
        found.try { |statement| TS.field(statement, "source") }.try { |source| KIT.includes?(@script.string(source)) } || false
      end

      # `runs` is nil for a registration that may not happen: what it adds is
      # left out, and what it may drop still counts.
      private def callback(node : Node?, hook : String?, runs : Bool?) : Nil
        function = node.try { |value| @script.function(value) }
        return @certain = false unless function && hook == "pages:extend"
        first = TS.field(function, "parameter") || TS.field(function, "parameters").try { |list| TS.first_named_arg(list) } || return
        first = TS.field(first, "pattern") || first
        return @certain = false unless type(first) == "identifier"
        name, touched, moves = text(first), false, false
        TS.walk(TS.field(function, "body") || return) do |use|
          case type(use)
          when "identifier"
            next unless text(use) == name && @script.declaration(use).try(&.id) == function.id
            used = @script.runs?(use, function)
            touched = true if used != false && page_use(use, runs && used)
          when "call_expression"
            moves ||= moves_page?(use) && @script.runs?(use, function) != false
          when "assignment_expression", "augmented_assignment_expression"
            left = TS.field(use, "left")
            moves ||= moved?(left) && @script.runs?(use, function) != false if left
          end
        end
        @certain = false if touched && moves
      end

      # Whether this use of the page array hands out its pages. What it adds is
      # reported only when it `runs`.
      private def page_use(use : Node, runs : Bool?) : Bool
        parent = TS.parent(use)
        while parent && WRAPPERS.includes?(type(parent))
          parent = TS.parent(parent)
        end
        return false unless parent
        case type(parent)
        when "for_in_statement", "spread_element"
          return true
        when "member_expression"
          outer = TS.parent(parent)
          name = property_name(parent)
          if outer && type(outer) == "call_expression" && TS.field(outer, "function").try(&.id) == parent.id
            pushed(outer, name == "unshift") if runs && name.in?("push", "unshift")
            return false if KEEPS.includes?(name)
            return true if ITERATES.includes?(name)
          elsif name == "length" && !(outer && type(outer).in?("assignment_expression", "augmented_assignment_expression", "update_expression"))
            return false
          end
        end
        @certain = false
      end

      # Whether an assignment to `target` can give a page another URL.
      private def moved?(target : Node) : Bool
        case type(target)
        when "member_expression" then MOVES.includes?(property_name(target))
        when "subscript_expression"
          key = TS.field(target, "index").try { |index| @script.string(index) }
          key.nil? || MOVES.includes?(key)
        else false
        end
      end

      private def moves_page?(call : Node) : Bool
        callee = TS.field(call, "function")
        name = property_name(callee) if callee && type(callee) == "member_expression"
        return true if REMOVES.includes?(name)
        return false if name.in?("push", "unshift", "includes")
        # `rewrite(page)`: what it does to the page is not visible here.
        TS.field(call, "arguments").try { |list| TS.each_named_arg(list) { |item| return true if type(item) == "identifier" } }
        false
      end

      private def pushed(call : Node, first : Bool) : Nil
        arguments = TS.field(call, "arguments") || return
        TS.each_named_arg(arguments) { |item| page(TS.unwrap_expression(item), nil, first) }
      end

      # `{ path, file, children }`; a relative child path joins its parent's.
      private def page(object : Node, parent : String?, first : Bool) : Nil
        return unless type(object) == "object"
        node, _ = @script.property(object, "path")
        path = node.try { |value| @script.string(value) }
        if path && !path.starts_with?('/')
          path = parent && (path.empty? ? parent : "#{parent.rstrip('/')}/#{path}")
        end
        meta = component_meta(object)
        path = meta.certain ? meta.path || path : nil
        # Without a component or a redirect the entry only holds its children.
        served = {"file", "redirect"}.any? do |key|
          found, known = @script.property(object, key)
          found || !known
        end
        if path && served
          aliases = @script.property(object, "alias")[0].try { |value| @script.strings(value)[0] } || [] of String
          name = meta.name || @script.property(object, "name")[0].try { |value| @script.string(value) }
          @pushes << Push.new(([path] + aliases + meta.aliases).uniq, TS.node_start_row(object) + 1, name, first)
        end
        children = @script.property(object, "children")[0].try { |value| TS.unwrap_expression(value) }
        TS.each_named_arg(children) { |child| page(TS.unwrap_expression(child), path, first) } if children && type(children) == "array"
      end

      # The component's own override; unknown when its `file` cannot be read.
      private def component_meta(object : Node) : Meta
        node, known = @script.property(object, "file")
        return Meta.new(certain: known) unless node
        @script.file_path(node).try { |file| @component.call(file) } || Meta.new(certain: false)
      end

      private def property_name(member : Node) : String?
        TS.field(member, "property").try { |name| text(name) }
      end

      private def type(node : Node) : String
        @script.type(node)
      end

      private def text(node : Node) : String
        @script.text(node)
      end
    end
  end
end
