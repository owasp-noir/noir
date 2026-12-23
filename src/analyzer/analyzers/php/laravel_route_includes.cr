require "./laravel_values"

# The route files each `require`, `->group($file)` or `loadRoutesFrom($file)`
# loads, and under what: its operand and the prefixes of the groups around it,
# evaluated once per entry of the `foreach` loops around it.
module Analyzer::Php
  class Laravel < PhpEngine
    # What a loop variable holds in one iteration of `loop` (nil: not known).
    record LoopBinding, loop : Noir::PhpBlockParser::Node, value : String?

    record RouteMount, prefix : String = "", middleware : Array(String) = [] of String, unresolved : Bool = false, constraints : Hash(String, String) = NO_CONSTRAINTS

    # A reference loads its file always; under a condition, or as far as the
    # text around a literal tells; or never: only assigned, tested, published.
    enum Standing
      Certain
      Stated
      Named
    end

    # `mount` comes on top of the mounts of `source` when that is a route file.
    record RouteFileRef, source : String, at : Int32, mount : RouteMount, standing : Standing, relative : Bool, once : Bool = false, looped : Bool = false

    # A `group(` call: the start of its chain, its parentheses, its text up to
    # the last argument (`operand`), and what it adds.
    record WiringGroup, start : Int32, open : Int32, close : Int32, prelude : String, operand : Range(Int32, Int32), mount : RouteMount

    FILE_OBJECT_RE = /\G\s*(?:\(\s*string\s*\)\s*)?\$(\w++)(?:\s*->\s*(get\w+)\s*\(\s*(?:(['"])([^'"$]*)\3\s*)?\))?(?!\s*(?:[(\[]|::|->))/

    # The operands `eval_php_operand` reads only while `scope.bound` is set.
    private def eval_file_operand(expr : String, pos : Int32, scope : ValueScope, depth : Int32) : Tuple(String, Int32)?
      if m = expr.match(/\G\s*(__DIR__|__FILE__|DIRECTORY_SEPARATOR)\b/, pos)
        file = Noir::PathScope.expand(scope.file)
        {m[1] == "__FILE__" ? file : (m[1] == "__DIR__" ? File.dirname(file) : "/"), m.end(0)}
      elsif m = expr.match(/\G\s*"([^"\\]*\$[^"\\]*)"/, pos)
        text = m[1].gsub(/\{(\$[^{}]+)\}|(\$\w++)(?!->|\[)/) { |_, v| eval_php_string(v[1]? || v[2], scope, depth + 1) || "$" }
        {text, m.end(0)} unless text.includes?('$')
      elsif m = expr.match(FILE_OBJECT_RE, pos)
        path = php_variable(m[1], scope, depth) || return
        file_part(path, m[2]? || "getPathname", m[4]? || "").try { |part| {part, m.end(0)} }
      elsif m = expr.match(/\G\s*\\?(dirname|basename|pathinfo|base_path|app_path)\s*\(/, pos)
        close = php_scan(expr, m.end(0), "")
        args = Noir::TopLevelSplit.split(expr[m.end(0)...close], ',', ARRAY_SPLIT_RULES).reject(&.empty?)
        path = args.empty? ? "" : eval_php_string(args[0], scope, depth + 1) || return
        value = case m[1]
                when "dirname"  then (args[1]? || "1").to_i?.try { |levels| (1..Math.min(levels, 32)).reduce(path) { |dir, _| File.dirname(dir) } }
                when "pathinfo" then file_part(path, args[1]? || "")
                when "basename" then file_part(path, "getBasename", args[1]? ? eval_php_string(args[1], scope, depth + 1) || return : "")
                else                 File.join(scope.base, m[1] == "app_path" ? "app" : "", path) unless scope.base.empty?
                end
        value.try { |part| {part, close + 1} }
      end
    end

    # `path` as a method of an `SplFileInfo` or a `pathinfo` flag reads it.
    private def file_part(path : String, part : String, suffix : String = "") : String?
      case part
      when "getPathname", "getRealPath"                       then path
      when "getFilename", "getBasename", "PATHINFO_BASENAME"  then File.basename(path, suffix)
      when "getFilenameWithoutExtension", "PATHINFO_FILENAME" then File.basename(path, File.extname(path))
      when "getExtension", "PATHINFO_EXTENSION"               then File.extname(path).lchop('.')
      end
    end

    # `expr` as {key, value} entries, each nil when it is not a known string:
    # a literal array, a scanned file list, or a variable holding one.
    private def php_list(expr : String, scope : ValueScope, depth : Int32 = 0) : Array(Tuple(String?, String?))?
      expr = expr.sub(/\s*\?[:?]\s*(?:\[\s*\]|array\s*\(\s*\))\s*\z/, "").strip
      if m = expr.match(/\A\$(\w+)\z/)
        source = variable_source(m[1], scope, depth)
        php_list(source[0], source[1], depth + 1) if source.is_a?(Tuple)
      elsif m = expr.match(/\A\\?(?:glob|([\w\\]+)::(files|allFiles|glob))\s*\((.*)\)\z/m)
        return unless m[1]?.nil? || qualify_class(m[1], scope.imports, scope.namespace).in?("File", "Illuminate\\Support\\Facades\\File")
        path = eval_php_string(m[3], scope, 1)
        scanned_php_files(path, m[2]? || "glob").map { |file| {nil.as(String?), file.as(String?)} } if path && Path.new(path).absolute?
      elsif open = expr.match(/\A(?:\[|array\s*\()/i).try(&.end(0))
        parser = Noir::PhpBlockParser.new(expr, php_mode: true)
        entries = parser.array_entries(open - 1) if parser.close_of(open - 1) == expr.size - 1
        entries.try &.map { |entry| {entry.key, entry.value}.map(&.try { |range| eval_php_string(parser.lexer.source(range), scope, 1) }) }
      end
    end

    # The scanned PHP files, no dot files, that `glob($path)` or `File` lists.
    private def scanned_php_files(path : String, kind : String) : Array(String)
      return [] of String if kind == "glob" && path.matches?(/\*\*|[\[\]{}\\]/)
      path = Noir::PathScope.expand(path)
      dir = kind == "glob" ? File.dirname(path[0...(path.index(/[*?]/) || path.size)] + "_") : path
      CodeLocator.instance.source_files_under(dir, ".php").map { |file| Noir::PathScope.expand(file) }.select do |file|
        !file.lchop(dir).includes?("/.") && (kind == "glob" ? File.match?(path, file) : kind == "allFiles" || File.dirname(file) == dir)
      end
    end

    # `scope` once per iteration of `loops`, outermost first. A loop that is
    # not over a `php_list`, or that writes its variables, binds nothing.
    private def loop_scopes(loops : Array(Noir::PhpBlockParser::Node), scope : ValueScope, lexer : Noir::PhpLexer) : Array(ValueScope)
      loops.reduce([scope]) do |scopes, loop|
        head = loop.head.try { |range| lexer.source(range).match(/\A(.*\S)\s*\bas\s+(?:\$(\w+)\s*=>\s*)?\$(\w+)\s*\z/m) }
        code = lexer.masked[loop.body].join
        next scopes if head.nil? || code.matches?(DYNAMIC_WRITES_RE) || !loop_vars_kept?(code, [head[2]?, head[3]].compact)
        scopes.flat_map do |outer|
          entries = php_list(head[1], outer.copy_with(at: loop.start))
          next [outer] unless entries && entries.size * scopes.size <= LoopBudget::MAX
          entries.map do |(key, value)|
            bound = (outer.bound || {} of String => LoopBinding).merge({head[3] => LoopBinding.new(loop, value)})
            head[2]?.try { |name| bound[name] = LoopBinding.new(loop, key) }
            outer.copy_with(bound: bound)
          end
        end
      end
    end

    # Whether control enters every one of `nodes`; nil when one is a loop or a
    # condition that is not read. Comparisons, `in_array` and `str_contains`
    # (and its kin, below the project root) of known strings are.
    private def enters?(nodes : Array(Noir::PhpBlockParser::Node), scope : ValueScope, lexer : Noir::PhpLexer) : Bool?
      results = nodes.map do |node|
        next scope.bound.try(&.each_value.any?(&.loop.== node)) || nil if node.kind.foreach?
        next node.code_unit? || node.kind.class? || node.kind.block? || node.kind.try? || nil unless node.kind.if? && (head = node.head)
        here = scope.copy_with(at: head.begin)
        if m = lexer.source(head).match(/\A\s*(!?)\s*in_array\s*\((.*?),\s*((?:\[|array\s*\().*?[\])])\s*(?:,\s*true\s*)?\)\s*\z/m)
          needle, list = eval_php_string(m[2], here, 1), php_list(m[3], here).try(&.map(&.[1]))
          list.includes?(needle) == m[1].empty? if needle && list && !list.includes?(nil)
        elsif m = lexer.source(head).match(/\A\s*(!?)\s*str_(contains|starts_with|ends_with)\s*\((.*),(.*)\)\s*\z/m)
          text, part = {m[3], m[4]}.map { |side| eval_php_string(side, here, 1).try(&.lchop(here.base)) }
          (m[2] == "contains" ? text.includes?(part) : m[2] == "ends_with" ? text.ends_with?(part) : text.starts_with?(part)) == m[1].empty? if text && part
        elsif m = lexer.source(head).match(/\A\s*([^!\s].*?)\s*([!=])==?\s*(.+)\z/m)
          left, right = {m[1], m[3]}.map { |side| eval_php_string(side, here, 1) }
          (left == right) == (m[2] == "=") if left && right
        end
      end
      results.includes?(false) ? false : (results.includes?(nil) ? nil : true)
    end

    # The route files one source loads, each with the operand that names it.
    private def include_site_refs(groups : Array(WiringGroup), scope : ValueScope, relative : Bool) : Array(Tuple(String, RouteFileRef, Range(Int32, Int32)))
      refs = [] of Tuple(String, RouteFileRef, Range(Int32, Int32))
      parser = scope.parser || return refs
      lexer = parser.lexer
      code = lexer.masked.join
      sites = groups.map { |group| {group.start, group.operand, false} }
      code.scan(/(?<![\w$>:\\])(?:require|include)(_once)?\b|->\s*loadRoutesFrom\s*\(/i) do |m|
        sites << {m.begin(0), m.end(0)...php_scan(lexer.masked, m.end(0), ",;"), !m[1]?.nil?}
      end
      exits = code.scan(/\b(?:continue|break|return|throw|exit|die|goto)\b(?:\s*\d)?/).map { |m| {m.begin(0), m[0], parser.path(m.begin(0))} }
      sites.each do |(start, operand, once)|
        expr = lexer.source(operand).rstrip.rchop(',')
        at = operand.begin
        path = parser.path(at)
        loops = path.select { |node| node.kind.foreach? && node.body.includes?(at) }
        enclosing = groups.select { |group| group.open < at < group.close }
        skippable = code[(loops.last?.try(&.body.begin) || 0)...start].matches?(/(?:&&|\|\||\?|\b(?:and|or)\b)[^;{}]*\z/i)
        called = path.none? { |node| (node.kind.method? || node.kind.function?) && !node.name.in?("boot", "register", "map") && code.scan(/\b#{node.name}\b/).size < 2 }
        leaving = exits.select { |(_, _, nodes)| (unit = nodes.reverse_each.find(&.code_unit?)).nil? || path.includes?(unit) }
        loop_scopes(loops, scope.copy_with(klass: enclosing_class(parser, at, scope.namespace)), lexer).each do |entry|
          file = eval_php_string(expr, entry.copy_with(at: at))
          next unless file && Path.new(file).absolute? && scanned_file?(file)
          bound = entry.bound.try(&.first_value?.try(&.loop))
          outside, inside = path.partition { |node| bound.nil? || node.start < bound.start }
          in_loop, before = leaving.partition { |(_, _, nodes)| bound && nodes.includes?(bound) }
          runs = [skippable && bound ? nil : enters?(inside, entry, lexer)]
          in_loop.each do |(pos, word, nodes)|
            target = nodes.reverse_each.find { |node| LOOP_KINDS.includes?(node.kind) || node.kind.switch? }
            next if (word == "continue" && pos > at) || (word.in?("continue", "break") && target && !path.includes?(target))
            taken = enters?(nodes - path, entry, lexer)
            runs << (word == "continue" && !taken.nil? ? !taken : nil)
          end
          next if runs.any? { |run| run != true }
          certain = called && !skippable && before.none? { |(pos, _, _)| php_scan(lexer.masked, pos, ";") < at } && enters?(outside, entry, lexer)
          mount = enclosing.reduce(RouteMount.new) do |outer, group|
            next nested_mount(outer, group.mount) unless bound
            prefix = extract_group_prefix(group.prelude, entry.copy_with(at: group.start)) if group.operand.end == group.close
            nested_mount(outer, group.mount.copy_with(prefix: prefix || "", unresolved: prefix.nil?))
          end
          refs << {Noir::PathScope.expand(file), RouteFileRef.new(Noir::PathScope.expand(scope.file), at, mount, certain ? Standing::Certain : Standing::Stated, relative, once, !bound.nil?), operand}
        end
      end
      refs
    end

    # How a path literal outside every operand that was read stands.
    private def literal_standing(parser : Noir::PhpBlockParser, at : Int32) : Standing
      named = parser.path(at).any? { |node| !node.code_unit? && node.head.try(&.includes?(at)) }
      named ||= parser.lexer.masked[0...at].join.matches?(/(?:(?:\$\w+|\bconst\s+\w+)\s*=(?![=>])|\bpublishes\w*\s*\()[^;{}]*\z/)
      named ? Standing::Named : Standing::Stated
    end

    # The references that load a file: the first (one that names it before a
    # loop's, a provider's before a route file's), and each later one in a
    # loaded source that certainly mounts it again. A name is a last resort.
    private def loading_refs(all : Array(RouteFileRef), refs : Hash(String, Array(RouteFileRef))) : Array(RouteFileRef)
      known = all.partition(&.relative).reverse.flat_map(&.itself)
      sure = known.reject(&.standing.named?)
      first = sure.find { |ref| !ref.looped } || sure.first? || known.first? || return [] of RouteFileRef
      [first] + sure.select do |ref|
        next false if ref.once || ref.mount.unresolved
        next ref.at == first.at || ref.standing.certain? if ref.source == first.source
        ref.standing.certain? && ((ref.looped && !ref.relative) || refs.has_key?(ref.source) || !default_route_file_middleware(ref.source).empty?)
      end
    end

    private def nested_mount(outer : RouteMount, inner : RouteMount) : RouteMount
      RouteMount.new(build_full_path(outer.prefix, inner.prefix), outer.middleware + inner.middleware, outer.unresolved || inner.unresolved,
        merged_constraints(outer.constraints, NO_CONSTRAINTS, inner.constraints))
    end

    # Every mount of `file`, 64 at most: what loads it, on top of each mount of
    # the route file that is in, through at most 8 route files.
    private def mounts_of(file : String, refs : Hash(String, Array(RouteFileRef)), chain : Array(String) = [] of String) : Array(RouteMount)
      loading = refs[file]?.try { |all| loading_refs(all, refs) } unless chain.size > 8 || chain.includes?(file)
      mounts = (loading || [] of RouteFileRef).flat_map do |ref|
        ref.relative ? mounts_of(ref.source, refs, chain + [file]).map { |outer| nested_mount(outer, ref.mount) } : [ref.mount]
      end
      mounts << RouteMount.new(default_route_file_prefix(file), default_route_file_middleware(file)) if mounts.empty?
      mounts.uniq(&.prefix.strip('/')).first(64)
    end
  end
end
