# Crystal bindings for tree-sitter.
#
# Linked against the vendored libtree-sitter runtime plus per-grammar
# object files that we vendor under `grammars/<lang>/`. Each grammar ships a
# large auto-generated `parser.c` and a small hand-written `scanner.c`.
#
# The ldflags backtick command auto-compiles each grammar when its source
# files are newer than the corresponding `.o`, mirroring the pattern used in
# sibling project `hwaro/src/ext/stb_bindings.cr`.
#
# Upstream versions currently vendored:
#   tree-sitter-scala       v0.26.15 (tree-sitter/tree-sitter-scala)
#   tree-sitter-python      v0.23.6
#   tree-sitter-typescript  v0.23.2
#   tree-sitter-tsx         v0.23.2
#   tree-sitter-ruby        v0.23.1
#   tree-sitter-elixir      v0.3.5 (elixir-lang/tree-sitter-elixir)

require "../../miniparsers/extraction_result_cache"
require "../../utils/kotlin_escape"

class Fiber
  # Descent depth of the tree-sitter walk on this fiber's stack, see
  # `Noir::TreeSitter.each_named_child`.
  property noir_ts_walk_depth = 0
  # A walk cut short by the depth budget cannot seed a cache for shallower callers.
  property noir_ts_walk_cutoffs = 0_u64
  property noir_go_tree : Noir::TreeSitter::ParsedSource?
  property noir_rust_tree : Noir::TreeSitter::RustTree?
end

@[Link(ldflags: "`sh #{__DIR__}/build.sh`")]
lib LibTreeSitter
  # ----- Opaque types -----
  type TSParser = Void*
  type TSTree = Void*
  type TSLanguage = Void*

  # ----- Structs exposed by api.h -----
  struct TSPoint
    row : LibC::UInt
    column : LibC::UInt
  end

  struct TSNode
    context : LibC::UInt[4]
    id : Void*
    tree : Void*
  end

  # ----- Parser lifecycle -----
  fun ts_parser_new : TSParser
  fun ts_parser_delete(parser : TSParser)
  fun ts_parser_set_language(parser : TSParser, language : TSLanguage) : Bool
  fun ts_parser_parse_string(parser : TSParser, old_tree : TSTree, string : LibC::Char*, length : LibC::UInt) : TSTree
  fun ts_parser_set_timeout_micros(parser : TSParser, timeout_micros : UInt64)
  fun ts_parser_reset(parser : TSParser)

  # ----- Tree / node -----
  fun ts_tree_delete(tree : TSTree)
  fun ts_tree_root_node(tree : TSTree) : TSNode
  fun ts_node_string(node : TSNode) : LibC::Char*
  fun ts_node_type(node : TSNode) : LibC::Char*
  fun ts_node_symbol(node : TSNode) : UInt16
  fun ts_language_symbol_count(language : TSLanguage) : UInt32
  fun ts_language_symbol_name(language : TSLanguage, symbol : UInt16) : LibC::Char*
  fun ts_node_child_count(node : TSNode) : LibC::UInt
  fun ts_node_named_child_count(node : TSNode) : LibC::UInt
  fun ts_node_named_child(node : TSNode, index : LibC::UInt) : TSNode
  fun ts_node_named_descendant_for_byte_range(node : TSNode, start_byte : LibC::UInt, end_byte : LibC::UInt) : TSNode
  fun ts_node_child(node : TSNode, index : LibC::UInt) : TSNode
  fun ts_language_field_id_for_name(language : TSLanguage, name : LibC::Char*, name_length : LibC::UInt) : UInt16
  fun ts_node_child_by_field_id(node : TSNode, id : UInt16) : TSNode
  fun ts_node_child_by_field_name(node : TSNode, name : LibC::Char*, name_length : LibC::UInt) : TSNode
  fun ts_node_start_byte(node : TSNode) : LibC::UInt
  fun ts_node_end_byte(node : TSNode) : LibC::UInt
  fun ts_node_start_point(node : TSNode) : TSPoint
  fun ts_node_end_point(node : TSNode) : TSPoint
  fun ts_node_is_null(node : TSNode) : Bool
  fun ts_node_parent(node : TSNode) : TSNode
  fun ts_node_is_named(node : TSNode) : Bool
  fun ts_node_has_error(node : TSNode) : Bool

  # ----- Tree cursor -----
  # Visits children in O(1) amortised per step (goto_next_sibling),
  # versus `ts_node_named_child(node, i)` which re-walks the sibling
  # list from the start on every call (O(index)). Layout mirrors
  # `TSTreeCursor` in api.h exactly: {tree, id, context[3]}.
  struct TSTreeCursor
    tree : Void*
    id : Void*
    context : LibC::UInt[3]
  end

  fun ts_tree_cursor_new(node : TSNode) : TSTreeCursor
  fun ts_tree_cursor_delete(cursor : TSTreeCursor*)
  fun ts_tree_cursor_current_node(cursor : TSTreeCursor*) : TSNode
  fun ts_tree_cursor_goto_first_child(cursor : TSTreeCursor*) : Bool
  fun ts_tree_cursor_goto_next_sibling(cursor : TSTreeCursor*) : Bool

  # ----- Grammars (linked from vendored parser.o) -----
  fun tree_sitter_python : TSLanguage
  fun tree_sitter_scala : TSLanguage
  fun tree_sitter_go : TSLanguage
  fun tree_sitter_java : TSLanguage
  fun tree_sitter_kotlin : TSLanguage
  fun tree_sitter_javascript : TSLanguage
  fun tree_sitter_rust : TSLanguage
  fun tree_sitter_typescript : TSLanguage
  fun tree_sitter_tsx : TSLanguage
  fun tree_sitter_ruby : TSLanguage
  fun tree_sitter_elixir : TSLanguage
end

# Thin high-level facade. Keeps tree lifetime tied to an object so callers
# don't have to think about `ts_tree_delete`.
module Noir::TreeSitter
  # Recursion guard for AST walkers. Crystal's default fiber stack
  # is generous (~8 MB) but a malicious source file with deeply
  # nested syntax — `(((((((...)))))))` chains, deeply nested
  # object literals, recursive template expressions — could
  # cascade through a custom walker until the stack runs out. Real
  # production code rarely nests beyond ~100 levels, so 1024 is
  # comfortably above legitimate input and well below the stack
  # ceiling.
  MAX_AST_DEPTH = 1024

  # Per-language pool of idle parsers. Allocating a tree-sitter parser
  # plus binding a language on every `parse` is cheap individually but
  # adds up across the tens of thousands of files a monorepo scan
  # touches — every Python/Go/Java/Kotlin/JS/Rust analyzer reuses the
  # same grammar over and over. The pool keeps freshly-released parsers
  # alive so the next call skips both `ts_parser_new` and
  # `ts_parser_set_language`.
  #
  # tree-sitter parsers are not safe for concurrent use, so each fiber
  # checks one out for the duration of a `parse` call and returns it
  # when the block exits. The pool itself is mutex-guarded so the
  # checkout/checkin pair is fiber-safe under the MT runtime as well.
  @@parser_pool = Hash(UInt64, Array(LibTreeSitter::TSParser)).new
  @@parser_pool_mutex = Mutex.new

  private def self.checkout_parser(language : LibTreeSitter::TSLanguage) : LibTreeSitter::TSParser
    key = language.address
    @@parser_pool_mutex.synchronize do
      if bucket = @@parser_pool[key]?
        unless bucket.empty?
          return bucket.pop
        end
      end
    end

    parser = LibTreeSitter.ts_parser_new
    raise "ts_parser_new returned null" if parser.null?
    unless LibTreeSitter.ts_parser_set_language(parser, language)
      LibTreeSitter.ts_parser_delete(parser)
      raise "ts_parser_set_language failed (ABI mismatch?)"
    end
    parser
  end

  private def self.checkin_parser(language : LibTreeSitter::TSLanguage, parser : LibTreeSitter::TSParser)
    key = language.address
    @@parser_pool_mutex.synchronize do
      bucket = @@parser_pool[key] ||= [] of LibTreeSitter::TSParser
      bucket << parser
    end
  end

  # Idle parser count for a given language. Exposed for tests and
  # diagnostics; not part of the public API contract.
  def self.parser_pool_size(language : LibTreeSitter::TSLanguage) : Int32
    @@parser_pool_mutex.synchronize do
      (@@parser_pool[language.address]? || [] of LibTreeSitter::TSParser).size
    end
  end

  # Wall-clock ceiling for a single `ts_parser_parse_string` call.
  #
  # tree-sitter's error recovery is quadratic on badly-malformed input: a
  # 200 KB single line of unterminated string literals in a `.go` file
  # spends minutes inside `ts_parser__recover` before returning. Nothing
  # in noir can interrupt that — the parse is one blocking C call, so the
  # scan simply stops, with no output and no way to tell which file did
  # it. Source files are capped at `MediaFilter::MAX_FILE_SIZE` (10 MB) —
  # the larger `MAX_SPEC_FILE_SIZE` covers only specification documents,
  # which no vendored grammar parses — and a well-formed file that size
  # parses in well under a second, so ten
  # seconds is ~100x headroom over any legitimate input while still
  # bounding the pathological case.
  #
  # On expiry the parse returns null and `parse` raises, which the
  # per-file rescue in `parallel_analyze` / `scan_files` logs at debug —
  # one file dropped instead of the whole run.
  # Writable so a spec can force the expiry path deterministically — a
  # sub-millisecond ceiling times out on any non-trivial source, where
  # reproducing a real 10 s timeout would need a pathological fixture and
  # ten seconds of suite time. Nothing in a scan writes it: the value is
  # read once per parse and comes from `NOIR_PARSE_TIMEOUT_MS`.
  class_property parse_timeout_micros : UInt64 = timeout_micros_from_env(ENV["NOIR_PARSE_TIMEOUT_MS"]?)

  # Milliseconds to microseconds, clamped so an absurd value means "effectively
  # no limit" instead of an OverflowError that aborts every command at startup.
  def self.timeout_micros_from_env(raw : String?) : UInt64
    ms = raw.try(&.strip.to_u64?)
    Math.min(ms && ms > 0 ? ms : 10_000_u64, UInt64::MAX // 1000_u64) * 1000_u64
  end

  # Sources that already failed to parse, keyed by content fingerprint and
  # grammar.
  #
  # `parse_timeout_micros` bounds ONE `ts_parser_parse_string` call, but a
  # file is offered to every analyzer of its language, and each one parses it
  # independently — nine Rust analyzers each burn the full ceiling on the same
  # unparsable `.rs` file, so a 10 s bound costs 90 s. The verdict is a pure
  # function of (content, grammar), so remembering it turns that back into one
  # ceiling per file. A timeout is wall-clock and so not strictly
  # deterministic; that is the point — re-running a parse we already know
  # takes longer than the ceiling cannot succeed in less time on the second
  # try, it can only cost the ceiling again.
  #
  # Keyed on content rather than path because `parse` never sees a path, and
  # content is the better key anyway: the `CodeLocator` cache hands the same
  # string to sibling analyzers, and two paths holding identical bytes parse
  # identically.
  PARSE_FAILURE_MAX_ENTRIES = 4096

  @@parse_failures = Hash(UInt64, Bool).new
  @@parse_failure_mutex = Mutex.new

  # A second scan in the same process (diff mode, library use) gets a clean
  # slate, like every other content-keyed memo in the tree.
  Noir::ExtractionResultCache.register_clearer do
    @@parse_failure_mutex.synchronize { @@parse_failures.clear }
  end

  private def self.parse_failure_key(source : String, language : LibTreeSitter::TSLanguage) : UInt64
    Noir::ExtractionResultCache.source_fingerprint(source) &+
      language.address &* 0xd6e8feb86659fd93_u64
  end

  # Parses `source` with the given `language` and yields the root
  # `LibTreeSitter::TSNode`. The parser is checked out from a per-language
  # pool and returned when the block exits; the tree is freed in the
  # same `ensure`.
  def self.parse(source : String, language : LibTreeSitter::TSLanguage, &)
    failure_key = parse_failure_key(source, language)
    # Checked before `checkout_parser` so a known-bad file does not even
    # occupy a pool slot the other analyzers are waiting on.
    if @@parse_failure_mutex.synchronize { @@parse_failures.has_key?(failure_key) }
      raise "tree-sitter parse skipped: this source already failed to parse with this grammar"
    end

    parser = checkout_parser(language)
    begin
      timeout = parse_timeout_micros
      LibTreeSitter.ts_parser_set_timeout_micros(parser, timeout)
      tree = LibTreeSitter.ts_parser_parse_string(parser, Pointer(Void).null.as(LibTreeSitter::TSTree), source.to_unsafe, source.bytesize.to_u32)
      if tree.null?
        # A halted parser holds the partial parse so the next call can
        # resume it. We never resume — the parser goes straight back to
        # the shared pool — so reset it, or the next unrelated file
        # inherits this one's state.
        LibTreeSitter.ts_parser_reset(parser)
        @@parse_failure_mutex.synchronize do
          Noir::ExtractionResultCache.store_capped(
            @@parse_failures, failure_key, true, PARSE_FAILURE_MAX_ENTRIES
          )
        end
        raise "ts_parser_parse_string returned null (timed out after #{timeout // 1000}ms, or out of memory)"
      end
      begin
        yield LibTreeSitter.ts_tree_root_node(tree)
      ensure
        LibTreeSitter.ts_tree_delete(tree)
      end
    ensure
      checkin_parser(language, parser)
    end
  end

  # Parses `source` with the Python grammar and yields the root node.
  def self.parse_python(source : String, &)
    parse(source, LibTreeSitter.tree_sitter_python) { |root| yield root }
  end

  # Borrowed nodes are valid only inside with_go_tree. The slices in the
  # declaration index point into the file's existing source buffer.
  class ParsedSource
    getter source : String, root : LibTreeSitter::TSNode
    @declarations : Hash(Bytes, LibTreeSitter::TSNode)?

    def initialize(@source, @root)
    end

    def top_level_node(text : String) : LibTreeSitter::TSNode?
      return if TreeSitter.node_has_error?(@root)
      declarations = @declarations ||= begin
        table = Hash(Bytes, LibTreeSitter::TSNode).new
        TreeSitter.each_named_child(@root) do |node|
          start = LibTreeSitter.ts_node_start_byte(node).to_i
          size = LibTreeSitter.ts_node_end_byte(node).to_i - start
          table[@source.to_slice[start, size]] = node
        end
        table
      end
      declarations[text.to_slice]?
    end
  end

  # The Go route, middleware and binding extractors run in the same file
  # callback. Let them borrow that tree until the worker leaves the file.
  def self.with_go_tree(source : String, &)
    fiber = Fiber.current
    previous = fiber.noir_go_tree
    parse_go(source) do |root|
      fiber.noir_go_tree = ParsedSource.new(source, root)
      begin
        yield
      ensure
        fiber.noir_go_tree = previous
      end
    end
  end

  # Scala 2 and Scala 3 source files.
  def self.parse_scala(source : String, &)
    parse(source, LibTreeSitter.tree_sitter_scala) { |root| yield root }
  end

  # Parses `source` with the Go grammar and yields the root node.
  def self.parse_go(source : String, &)
    if (tree = Fiber.current.noir_go_tree) && tree.source.same?(source)
      yield tree.root
    else
      parse(source, LibTreeSitter.tree_sitter_go) { |root| yield root }
    end
  end

  # Parses `source` with the Java grammar and yields the root node.
  def self.parse_java(source : String, &)
    parse(source, LibTreeSitter.tree_sitter_java) { |root| yield root }
  end

  # Parses `source` with the Kotlin grammar and yields the root node.
  def self.parse_kotlin(source : String, &)
    parse(kotlin_parse_text(source), LibTreeSitter.tree_sitter_kotlin) { |root| yield root }
  end

  # Kotlin 2.2 multi-dollar strings (`@Value($$"${server.port}")`) are newer
  # than the vendored grammar, which turns the whole enclosing class into an
  # ERROR node: every route in it was lost. Parse a copy with the `$` run
  # before such a literal blanked and each `$` inside it made plain text.
  # Only `$` bytes change, never their count, so node offsets still index
  # the caller's `source`.
  def self.kotlin_parse_text(source : String) : String
    return source unless source.includes?(%($$"))

    bytes = source.to_slice.dup
    size = bytes.size
    i = 0
    while i < size
      byte = bytes[i]
      if byte == '/'.ord && i + 1 < size && bytes[i + 1] == '/'.ord
        while i < size && bytes[i] != '\n'.ord
          i += 1
        end
      elsif byte == '/'.ord && i + 1 < size && bytes[i + 1] == '*'.ord
        i += 2
        while i + 1 < size && !(bytes[i] == '*'.ord && bytes[i + 1] == '/'.ord)
          i += 1
        end
        i += 2
      elsif byte == '\''.ord
        i += 1
        while i < size && bytes[i] != '\''.ord && bytes[i] != '\n'.ord
          i += 1 if bytes[i] == '\\'.ord
          i += 1
        end
        i += 1
      elsif byte == '$'.ord || byte == '"'.ord
        run = 0
        while i + run < size && bytes[i + run] == '$'.ord
          run += 1
        end
        if run > 0 && (i + run >= size || bytes[i + run] != '"'.ord)
          i += run
          next
        end
        multi = run >= 2
        run.times { |offset| bytes[i + offset] = ' '.ord.to_u8 } if multi
        i = skip_kotlin_string(bytes, i + run, multi)
      else
        i += 1
      end
    end
    String.new(bytes)
  end

  # Past the string literal opening at `i`; with `plain`, each `$` in it is
  # rewritten to `_`. A `${...}` template is skipped by brace depth.
  private def self.skip_kotlin_string(bytes : Bytes, i : Int32, plain : Bool) : Int32
    size = bytes.size
    raw = i + 2 < size && bytes[i + 1] == '"'.ord && bytes[i + 2] == '"'.ord
    i += raw ? 3 : 1
    while i < size
      byte = bytes[i]
      if raw && byte == '"'.ord && i + 2 < size && bytes[i + 1] == '"'.ord && bytes[i + 2] == '"'.ord
        i += 3
        while i < size && bytes[i] == '"'.ord
          i += 1
        end
        return i
      elsif !raw && byte == '"'.ord
        return i + 1
      elsif !raw && byte == '\\'.ord
        i += 2
      elsif byte == '$'.ord && plain
        bytes[i] = '_'.ord.to_u8
        i += 1
      elsif byte == '$'.ord && i + 1 < size && bytes[i + 1] == '{'.ord
        depth = 0
        while i < size
          depth += 1 if bytes[i] == '{'.ord
          depth -= 1 if bytes[i] == '}'.ord
          i += 1
          break if depth == 0 && bytes[i - 1] == '}'.ord
        end
      elsif !raw && byte == '\n'.ord
        return i
      else
        i += 1
      end
    end
    i
  end

  # A handler lookup can enter another file before resolving a struct
  # back in the original one. Track only the live callbacks on this fiber.
  class RustTree
    getter source : String, root : LibTreeSitter::TSNode, previous : RustTree?

    def initialize(@source, @root, @previous)
    end
  end

  # Parses `source` with the Rust grammar and yields the root node.
  # Covers `.rs` files. Used by the Rust framework analyzers
  # (axum, actix-web, rocket, …) and the Rust callee extractor.
  def self.parse_rust(source : String, &)
    # Import and struct resolution can re-enter the parser while the route
    # walk still owns the same file's tree. Borrow it on this fiber only,
    # so a second parse cannot time out or hold two copies of the tree.
    fiber = Fiber.current
    previous = fiber.noir_rust_tree
    tree = previous
    while tree && !tree.source.same?(source)
      tree = tree.previous
    end
    if tree
      yield tree.root
    else
      parse(source, LibTreeSitter.tree_sitter_rust) do |root|
        fiber.noir_rust_tree = RustTree.new(source, root, previous)
        begin
          yield root
        ensure
          fiber.noir_rust_tree = previous
        end
      end
    end
  end

  # Parses `source` with the Ruby grammar and yields the root node.
  # Covers `.rb` files.
  def self.parse_ruby(source : String, &)
    parse(source, LibTreeSitter.tree_sitter_ruby) { |root| yield root }
  end

  # Elixir modules and scripts (.ex and .exs).
  def self.parse_elixir(source : String, &)
    parse(source, LibTreeSitter.tree_sitter_elixir) { |root| yield root }
  end

  # Parses JS-family `source` with the grammar `path`'s extension calls
  # for: TypeScript for `.ts` / `.mts` / `.cts`, TSX for `.tsx`, and
  # JavaScript (JSX included) for everything else, `""` among it.
  def self.parse_js_family(source : String, path : String, &)
    parse(source, js_family_language(path)) { |root| yield root }
  end

  def self.js_family_language(path : String) : LibTreeSitter::TSLanguage
    case File.extname(path).downcase
    when ".ts", ".mts", ".cts" then LibTreeSitter.tree_sitter_typescript
    when ".tsx"                then LibTreeSitter.tree_sitter_tsx
    else                            LibTreeSitter.tree_sitter_javascript
    end
  end

  # `(x)`, `x as T`, `x satisfies T`, `x!` and `<T>x` all evaluate to `x`.
  # Readers of literals, arrays, objects and handlers look through them, so
  # `'/a' as const` reads as `'/a'` and `(async () => {}) satisfies H` as the
  # arrow. Bounded: pathological `((((x))))` nesting stops at 32 layers.
  def self.unwrap_expression(node : LibTreeSitter::TSNode) : LibTreeSitter::TSNode
    32.times do
      inner = case node_type(node)
              when "parenthesized_expression", "as_expression", "satisfies_expression", "non_null_expression"
                first_named_arg(node)
              when "type_assertion" # `<T>x`: the type comes first
                last = nil.as(LibTreeSitter::TSNode?)
                each_named_arg(node) { |child| last = child }
                last
              end
      break unless inner
      node = inner
    end
    node
  end

  # --- Small helpers used by extractors. Kept here so callers don't
  # have to touch LibTreeSitter directly. ---

  def self.node_type(node : LibTreeSitter::TSNode) : String
    String.new(LibTreeSitter.ts_node_type(node))
  end

  # The grammar owns a small, fixed vocabulary. Copy each name once so
  # index walks can reuse Crystal strings without retaining AST nodes.
  private def self.node_types(language : LibTreeSitter::TSLanguage)
    Array(String?).new(LibTreeSitter.ts_language_symbol_count(language).to_i) do |i|
      ptr = LibTreeSitter.ts_language_symbol_name(language, i.to_u16)
      String.new(ptr) unless ptr.null?
    end
  end

  private ELIXIR_NODE_TYPES = node_types(LibTreeSitter.tree_sitter_elixir)
  private JAVA_NODE_TYPES   = node_types(LibTreeSitter.tree_sitter_java)
  private KOTLIN_NODE_TYPES = node_types(LibTreeSitter.tree_sitter_kotlin)
  private PYTHON_NODE_TYPES = node_types(LibTreeSitter.tree_sitter_python)
  private RUBY_NODE_TYPES   = node_types(LibTreeSitter.tree_sitter_ruby)
  private GO_NODE_TYPES     = node_types(LibTreeSitter.tree_sitter_go)
  private RUST_NODE_TYPES   = node_types(LibTreeSitter.tree_sitter_rust)
  private SCALA_NODE_TYPES  = node_types(LibTreeSitter.tree_sitter_scala)

  @[AlwaysInline]
  def self.scala_node_type(node : LibTreeSitter::TSNode) : String
    SCALA_NODE_TYPES[LibTreeSitter.ts_node_symbol(node).to_i]? || node_type(node)
  end

  @[AlwaysInline]
  def self.elixir_node_type(node : LibTreeSitter::TSNode) : String
    ELIXIR_NODE_TYPES[LibTreeSitter.ts_node_symbol(node).to_i]? || node_type(node)
  end

  # Rust parse trees only. Fall back for recovery symbols outside the table.
  @[AlwaysInline]
  def self.rust_node_type(node : LibTreeSitter::TSNode) : String
    RUST_NODE_TYPES[LibTreeSitter.ts_node_symbol(node).to_i]? || node_type(node)
  end

  # Java parse trees only. Error symbols fall outside the grammar table.
  @[AlwaysInline]
  def self.java_node_type(node : LibTreeSitter::TSNode) : String
    JAVA_NODE_TYPES[LibTreeSitter.ts_node_symbol(node).to_i]? || node_type(node)
  end

  # Go-only walks. Fall back for error symbols outside the grammar table.
  @[AlwaysInline]
  def self.go_node_type(node : LibTreeSitter::TSNode) : String
    GO_NODE_TYPES[LibTreeSitter.ts_node_symbol(node).to_i]? || node_type(node)
  end

  # Kotlin parse trees only. Error nodes are outside the grammar table.
  @[AlwaysInline]
  def self.kotlin_node_type(node : LibTreeSitter::TSNode) : String
    KOTLIN_NODE_TYPES[LibTreeSitter.ts_node_symbol(node).to_i]? || node_type(node)
  end

  # The symbol table is specific to the Ruby grammar.
  @[AlwaysInline]
  def self.ruby_node_type(node : LibTreeSitter::TSNode) : String
    RUBY_NODE_TYPES[LibTreeSitter.ts_node_symbol(node).to_i]? || node_type(node)
  end

  # Call only for nodes from parse_python. Error symbols are outside the
  # grammar table and fall back to the runtime's ordinary spelling.
  @[AlwaysInline]
  def self.python_node_type(node : LibTreeSitter::TSNode) : String
    PYTHON_NODE_TYPES[LibTreeSitter.ts_node_symbol(node).to_i]? || node_type(node)
  end

  # Node type names belong to the grammar and remain valid for the process.
  # Compare their bytes without allocating a Crystal string for a predicate.
  def self.node_type?(node : LibTreeSitter::TSNode, type : String) : Bool
    name = LibTreeSitter.ts_node_type(node)
    length = LibC.strlen(name)
    length == type.bytesize && LibC.memcmp(name, type.to_unsafe, length) == 0
  end

  def self.comment_node?(node : LibTreeSitter::TSNode) : Bool
    name = LibTreeSitter.ts_node_type(node)
    length = LibC.strlen(name).to_i
    length >= 7 && LibC.memcmp(name + length - 7, "comment".to_unsafe, 7) == 0
  end

  def self.node_has_error?(node : LibTreeSitter::TSNode) : Bool
    LibTreeSitter.ts_node_has_error(node)
  end

  def self.node_text(node : LibTreeSitter::TSNode, source : String) : String
    sb = LibTreeSitter.ts_node_start_byte(node).to_i
    eb = LibTreeSitter.ts_node_end_byte(node).to_i
    source.byte_slice(sb, eb - sb)
  end

  def self.node_start_row(node : LibTreeSitter::TSNode) : Int32
    LibTreeSitter.ts_node_start_point(node).row.to_i
  end

  # Row of a call's method name. A chained call node starts at the chain
  # head, so `app\n  .get(...)\n  .post(...)` would put every link on the
  # `app` line. JS `member_expression.property`, Java
  # `method_invocation.name` and Kotlin's trailing `navigation_suffix`
  # name the link (Kotlin wraps `.post("/x") { }` in a second call for the
  # trailing lambda); any other shape falls back to the call's own row.
  def self.call_name_row(call : LibTreeSitter::TSNode) : Int32
    if name = field(call, "name") || field(call, "function").try { |f| field(f, "property") }
      return node_start_row(name)
    end

    node = call
    while callee = first_named_child(node)
      case node_type(callee)
      when "navigation_expression"
        count = LibTreeSitter.ts_node_named_child_count(callee)
        return node_start_row(LibTreeSitter.ts_node_named_child(callee, count - 1))
      when "call_expression"
        node = callee
      else
        break
      end
    end
    node_start_row(node)
  end

  def self.node_end_row(node : LibTreeSitter::TSNode) : Int32
    LibTreeSitter.ts_node_end_point(node).row.to_i
  end

  def self.parent(node : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
    parent = LibTreeSitter.ts_node_parent(node)
    LibTreeSitter.ts_node_is_null(parent) ? nil : parent
  end

  # Field IDs belong to a particular grammar. A missing field has ID zero.
  def self.field_id(language : LibTreeSitter::TSLanguage, name : String) : UInt16
    LibTreeSitter.ts_language_field_id_for_name(language, name.to_unsafe, name.bytesize.to_u32)
  end

  @[AlwaysInline]
  def self.field(node : LibTreeSitter::TSNode, id : UInt16) : LibTreeSitter::TSNode?
    child = LibTreeSitter.ts_node_child_by_field_id(node, id)
    LibTreeSitter.ts_node_is_null(child) ? nil : child
  end

  def self.field(node : LibTreeSitter::TSNode, name : String) : LibTreeSitter::TSNode?
    child = LibTreeSitter.ts_node_child_by_field_name(node, name.to_unsafe, name.bytesize.to_u32)
    LibTreeSitter.ts_node_is_null(child) ? nil : child
  end

  # 0-based row of a declaration's `name` field: the signature line, which
  # sits below however many annotation lines the declaration starts with.
  def self.name_row(node : LibTreeSitter::TSNode) : Int32?
    field(node, "name").try { |name| node_start_row(name) }
  end

  def self.first_named_child(node : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
    # The lookup already returns a null node when no named child exists.
    child = LibTreeSitter.ts_node_named_child(node, 0_u32)
    child unless child.id.null?
  end

  ESCAPE_SEQUENCE_RE = /\\(?:u\{([0-9A-Fa-f]{1,6})\}|u([0-9A-Fa-f]{4})|x([0-9A-Fa-f]{2})|(.))/m

  # The value of the backslash escapes in `text`: an `escape_sequence` node
  # (Java/JS), or a Kotlin `string_content`, which keeps its escapes inline.
  # `\\` → `\`, `\"` → `"`, `\n` → newline, `é` → `é`; any other `\c`
  # is `c`, as in JavaScript.
  def self.unescape(text : String) : String
    return text unless text.includes?('\\')
    text.gsub(ESCAPE_SEQUENCE_RE) do |seq, match|
      if hex = match[1]? || match[2]? || match[3]?
        code = hex.to_i(16)
        code <= Char::MAX_CODEPOINT && !(0xD800..0xDFFF).includes?(code) ? code.chr.to_s : seq
      else
        case char = match[4]
        when "n" then "\n"
        when "t" then "\t"
        when "r" then "\r"
        else          char
        end
      end
    end
  end

  # A Kotlin `string_content` child of `literal`, decoded. The grammar keeps
  # escapes inline in the content; a raw `"""` string has none to decode.
  def self.kotlin_string_content(content : LibTreeSitter::TSNode, literal : LibTreeSitter::TSNode, source : String) : String
    text = node_text(content, source)
    return text if source.byte_slice?(LibTreeSitter.ts_node_start_byte(literal).to_i, 3) == %(""")
    Noir::KotlinEscape.decode(text)
  end

  # A string literal's `string_fragment` and decoded `escape_sequence` text,
  # or its raw text minus the surrounding double quotes when the grammar
  # exposes no fragments.
  def self.decode_string_literal(node : LibTreeSitter::TSNode, source : String) : String
    buf = String.build do |io|
      each_named_child(node) do |child|
        case node_type(child)
        when "string_fragment" then io << node_text(child, source)
        when "escape_sequence" then io << unescape(node_text(child, source))
        end
      end
    end
    return buf unless buf.empty?
    raw = node_text(node, source)
    return "" if raw == "''"
    raw.size >= 2 && raw.starts_with?('"') && raw.ends_with?('"') ? raw[1..-2] : raw
  end

  # Above this many named children, switch from indexed access to a
  # tree cursor. `ts_node_named_child(node, i)` is O(i) (it re-walks the
  # sibling list each call), so the indexed loop is O(n^2) in the child
  # count; a cursor walks each child in O(1) amortised but costs one
  # allocation to set up. Small nodes stay on the allocation-free
  # indexed path; wide nodes (large class bodies, `program` roots on big
  # files) take the cursor and avoid the quadratic. Both paths yield the
  # exact same named children in the same order.
  NAMED_CHILD_CURSOR_THRESHOLD = 8

  # The nesting level of `each_named_child` / `descend` frames lives on the
  # fiber (`Fiber#noir_ts_walk_depth`), not the thread: walks on fibers that
  # share a thread interleave whenever one suspends mid-walk (a `logger`
  # write inside a walker block), and their save/restore frames then unwind
  # out of order. A thread-wide counter is left at a stale value for good,
  # truncating every later walk on that thread. Per fiber, each stack only
  # ever sees its own frames, so the save/restore always balances.

  # Iterates named children without allocating an array.
  #
  # Yields nothing once the walk has descended `MAX_AST_DEPTH` levels.
  # Practically every extractor in the tree descends by recursing inside
  # this block, so bounding it here bounds all of them at once: the
  # alternative is threading a `depth` parameter through ~300 hand-rolled
  # walkers and remembering to do it in the next one. A source file with
  # thousands of nested syntactic constructs (`((((...))))`, chained
  # builders, generated code) otherwise recurses until the fiber stack
  # runs out, and a stack overflow is a hard abort — it kills the whole
  # scan, not just the file, and no `rescue` in `parallel_analyze` can
  # catch it. Walkers that thread their own `depth` against
  # `MAX_AST_DEPTH` still cut earlier and more precisely; this is the
  # backstop for the ones that don't.
  #
  # The cursor path lives in a separate `@[NoInline]` method on purpose:
  # these extractors recurse through `each_named_child`'s block, so any
  # local this method reserves (notably the 32-byte `TSTreeCursor`) is
  # paid at every recursion level. Keeping the cursor out of this frame
  # preserves the small original frame for the common narrow-node path,
  # so legitimate deep input stays well inside the stack (guarded by
  # spec/unit_test/miniparser/extractor_recursion_depth_spec).
  def self.each_named_child(node : LibTreeSitter::TSNode, &)
    count = LibTreeSitter.ts_node_named_child_count(node)
    return if count == 0

    fiber = Fiber.current
    depth = fiber.noir_ts_walk_depth
    if depth >= MAX_AST_DEPTH
      fiber.noir_ts_walk_cutoffs &+= 1
      return
    end
    fiber.noir_ts_walk_depth = depth + 1

    begin
      if count <= NAMED_CHILD_CURSOR_THRESHOLD
        count.times do |i|
          yield LibTreeSitter.ts_node_named_child(node, i.to_u32)
        end
      else
        each_named_child_via_cursor(node) { |child| yield child }
      end
    ensure
      fiber.noir_ts_walk_depth = depth
    end
  end

  # `each_named_child` minus comments. Grammars attach comments as named
  # extra nodes anywhere, so `f("/a", // note` + newline + `g)` has three
  # named arguments; readers that index or count arguments must skip them.
  def self.each_named_arg(node : LibTreeSitter::TSNode, &)
    each_named_child(node) { |child| yield child unless comment_node?(child) }
  end

  # First argument with comments skipped, see `each_named_arg`.
  def self.first_named_arg(node : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
    each_named_arg(node) { |child| return child }
    nil
  end

  # Argument count with comments skipped, see `each_named_arg`.
  def self.named_arg_count(node : LibTreeSitter::TSNode) : Int32
    count = 0
    each_named_arg(node) { count += 1 }
    count
  end

  # Runs the block one level deeper on the same budget as
  # `each_named_child`, or returns nil without running it once that budget
  # is spent. For recursion that descends through `field(...)` instead —
  # the callee extractors' `a.b.c` receiver builders recurse once per
  # chain link, and a generated `x.b.b.b…(1)` chain of 100k links
  # overflowed the stack and aborted the whole scan.
  def self.descend(&)
    fiber = Fiber.current
    depth = fiber.noir_ts_walk_depth
    if depth >= MAX_AST_DEPTH
      fiber.noir_ts_walk_cutoffs &+= 1
      return
    end
    fiber.noir_ts_walk_depth = depth + 1
    begin
      yield
    ensure
      fiber.noir_ts_walk_depth = depth
    end
  end

  # Pre-order walk: yields `node`, then every named descendant. Depth is
  # bounded by `each_named_child`.
  def self.walk(node : LibTreeSitter::TSNode, &block : LibTreeSitter::TSNode ->)
    block.call(node)
    each_named_child(node) do |child|
      walk(child, &block)
    end
  end

  @[NoInline]
  private def self.each_named_child_via_cursor(node : LibTreeSitter::TSNode, &)
    cursor = LibTreeSitter.ts_tree_cursor_new(node)
    begin
      has_child = LibTreeSitter.ts_tree_cursor_goto_first_child(pointerof(cursor))
      while has_child
        child = LibTreeSitter.ts_tree_cursor_current_node(pointerof(cursor))
        yield child if LibTreeSitter.ts_node_is_named(child)
        has_child = LibTreeSitter.ts_tree_cursor_goto_next_sibling(pointerof(cursor))
      end
    ensure
      LibTreeSitter.ts_tree_cursor_delete(pointerof(cursor))
    end
  end
end
