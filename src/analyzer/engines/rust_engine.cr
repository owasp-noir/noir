require "../../miniparsers/rust_string_literal"
require "../../models/analyzer"
require "./file_scan_engine"
require "../../miniparsers/rust_callee_extractor"
require "../../miniparsers/rust_callee_extractor_ts"
require "../../miniparsers/rust_struct_fields"
require "../../miniparsers/rust_use_imports"
require "../../miniparsers/rust_cfg"
require "../../miniparsers/rust_bindings"
require "../../miniparsers/cargo_dependency"
require "../../ext/tree_sitter/tree_sitter"

module Analyzer::Rust
  abstract class RustEngine < FileScanEngine
    record CargoManifest, path : String, root : String, content : String
    record CargoManifestIndex,
      manifests : Array(CargoManifest),
      directories : Hash(String, Bool),
      package_directories : Set(String)

    # Lower-case verb names the route macros and builders are spelled with.
    HTTP_VERBS = Set{"get", "post", "put", "delete", "patch", "head", "options"}

    # Expand `any` / `all` (case-insensitive) into the seven
    # canonical HTTP methods. Anything else passes through as a
    # single-element list.
    def self.fan_out_verbs(verb : String) : Array(String)
      case verb.upcase
      when "ANY", "ALL"
        ANY_ROUTE_HTTP_METHODS
      else
        [verb]
      end
    end

    # `.rs` sources from the extension index; test-path and crate-root
    # gating lives in `scan_accepts?`.
    protected def scan_target_files : Array(String)
      get_files_by_extension(".rs")
    end

    protected def scan_accepts?(path : String) : Bool
      # Most files in a workspace can belong to unrelated crates. Reject
      # them before normalizing a scan-relative path and checking its role.
      if roots = crate_roots
        return false unless path_under_crate_roots?(path, roots)
      end
      !RustEngine.test_path?(base_relative_path(path))
    end

    # Rust analyzers with project-wide route indexes must use the same file
    # gate as the per-file pass. Walking every registered `.rs` file here
    # lets unrelated crates contribute routes and parses test/unsupported
    # crates that the analyzer itself will discard. Cache the accepted set because
    # several indexes may need it before the main file scan.
    @accepted_rust_files : Array(String)?

    protected def accepted_rust_files : Array(String)
      @accepted_rust_files ||= scan_target_files.select { |path| scan_accepts?(path) }
    end

    # Indexing adapters have already filtered the snapshot. Reuse that
    # order rather than repeating the Cargo and file-role checks in workers.
    protected def indexed_scan_files : Array(String)?
      @accepted_rust_files
    end

    protected def ordered_file_scan(&block : String -> T?) : Array(T) forall T
      files = indexed_scan_files
      return super(&block) unless files
      ordered_parallel_analyze(files) do |path|
        value = nil.as(T?)
        isolating_file_errors(path) { value = block.call(path) }
        value
      end
    end

    # A path prefix alone (e.g. #[tokio::test]) does not identify a route.
    # Leave comments between segments or before the arguments to the parser.
    ROUTE_ATTRIBUTE = /\[\s*(?:::\s*)?(?:(?:r#)?\w+\s*::\s*)*(?:\/|(?:r#)?\w+\s*\/|(?:r#)?(?:get|post|put|patch|delete|head|options|route)\s*[(\[{]|(?:r#)?server\s*(?:[(\[{]|\]))/i

    protected def route_attribute_candidate?(source : String) : Bool
      source.includes?('#') && source.matches?(ROUTE_ATTRIBUTE)
    end

    # The Cargo dependencies that identify this analyzer's framework. An
    # analyzer that declares them is only shown files inside a crate that
    # actually depends on one — without that, every Rust analyzer sees every
    # `.rs` file in the scan and the route DSLs are close enough to collide.
    # axum's `.route("/foo", get(handler))` and actix's glob-imported
    # `.route("/foo", get().to(handler))` are the same tree, so actix read
    # axum's whole router as its own. Default is empty, meaning no gate.
    protected def crate_dependencies : Array(String)
      [] of String
    end

    # Directories holding a package `Cargo.toml` that depends on one of
    # `crate_dependencies`. `nil` means there is no gate (the analyzer has no
    # framework dependencies, or this is a source-only checkout without Cargo
    # metadata); an empty set means manifests exist but no package uses this
    # framework, so the analyzer should accept no Rust files.
    private def crate_roots : Set(String)?
      @crate_roots_mutex.synchronize do
        unless @crate_roots_computed
          @crate_roots = compute_crate_roots
          @crate_roots_computed = true
        end
        @crate_roots
      end
    end

    @crate_roots : Set(String)?
    @crate_roots_computed = false
    @crate_roots_mutex = Mutex.new

    private def compute_crate_roots : Set(String)?
      dependencies = crate_dependencies
      return if dependencies.empty?

      manifests = cargo_manifest_index.manifests
      # Preserve scans of source-only checkouts that have no Cargo metadata.
      # With manifests present, an empty set means the framework dependency
      # was not declared anywhere and this analyzer should not claim those files.
      return if manifests.empty?

      roots = Set(String).new
      package_directories = cargo_package_dirs
      # Parse each workspace once, even when hundreds of crates inherit
      # the same dependency. Keep aliases local to this scan and workspace.
      aliases = {} of String => Hash(String, String)
      manifests.each do |candidate|
        next unless cargo_manifest_dirs[candidate.root]?
        next unless candidate.content.includes?('\\') || dependencies.any? { |name| candidate.content.includes?(name) }
        renames = Noir::CargoDependency.workspace_aliases(candidate.content)
        # A rename can expose the framework under another key, or hide
        # it by reusing the framework's name for an unrelated dependency.
        renames.select! { |key, package| dependencies.includes?(key) || dependencies.includes?(package) }
        aliases[candidate.root] = renames unless renames.empty?
      end
      manifests.each do |manifest|
        # A virtual workspace can declare shared dependencies, but it is not
        # a crate and must not make every source beneath it analyzer-owned.
        next unless package_directories.includes?(manifest.root)
        inherited = inherited_aliases(manifest.root, aliases) unless aliases.empty?
        next unless dependencies.any? { |name| Noir::CargoDependency.package_uses?(manifest.content, name, inherited) }
        roots << manifest.root
      end
      roots
    end

    # Only the nearest workspace can supply workspace.dependencies. Stop
    # there even if it declares no aliases. Keep crate_scope_for broader:
    # nested projects can import shared structs via path dependencies.
    private def inherited_aliases(dir : String, aliases : Hash(String, Hash(String, String))) : Hash(String, String)?
      manifests = cargo_manifest_dirs
      loop do
        return aliases[dir]? if manifests[dir]?
        parent = File.dirname(dir)
        return if parent == dir
        dir = parent
      end
    end

    # The key that scopes a project-wide mount / prefix index for `path`: its
    # Cargo workspace root, else its nearest crate root, else the scan base.
    # Keying by scan base alone let two unrelated crates scanned as one `-b`
    # share an index, so one crate's `scope("/a")` prefixed the other's
    # same-named handlers. A workspace stays one scope because its member
    # crates mount each other's routers.
    protected def crate_scope_for(path : String) : String
      manifests = cargo_manifest_dirs
      return configured_base_for(path) if manifests.empty?

      dir = File.dirname(Noir::PathScope.expand(path))
      nearest = nil
      workspace = nil
      loop do
        unless (is_workspace = manifests[dir]?).nil?
          nearest ||= dir
          workspace = dir if is_workspace
        end
        parent = File.dirname(dir)
        break if parent == dir
        dir = parent
      end
      workspace || nearest || configured_base_for(path)
    end

    # Normalized directory of every scanned `Cargo.toml` => whether it
    # declares a `[workspace]`.
    private def cargo_manifest_dirs : Hash(String, Bool)
      cargo_manifest_index.directories
    end

    # Directories of the manifests that declare a `[package]`: a virtual
    # `[workspace]`-only manifest is not a crate, so it never owns a file.
    private def cargo_package_dirs : Set(String)
      cargo_manifest_index.package_directories
    end

    CARGO_PACKAGE_RE = /(?m)^\s*\[package\]/

    CARGO_WORKSPACE_RE = /(?m)^\s*\[workspace\]/

    # Crate gating, workspace scoping and module resolution all need Cargo
    # metadata. Keep one immutable snapshot so they don't each enumerate and
    # read the same manifests independently.
    private def cargo_manifest_index : CargoManifestIndex
      @cargo_manifest_index_mutex.synchronize do
        @cargo_manifest_index ||= begin
          manifests = [] of CargoManifest
          directories = {} of String => Bool
          package_directories = Set(String).new
          get_files_by_basename("Cargo.toml").each do |file|
            root = Noir::PathScope.normalize_root(File.dirname(file))
            content = read_file_content(file) rescue ""
            manifests << CargoManifest.new(file, root, content)
            directories[root] = content.matches?(CARGO_WORKSPACE_RE)
            package_directories << root if content.matches?(CARGO_PACKAGE_RE)
          end
          CargoManifestIndex.new(manifests, directories, package_directories)
        end
      end
    end

    @cargo_manifest_index : CargoManifestIndex?
    @cargo_manifest_index_mutex = Mutex.new

    # A file belongs to the crate of its nearest `Cargo.toml`, so it is shown
    # to the analyzer only when that crate depends on the framework. Counting
    # every file under a dependent crate's directory read a workspace root's
    # whole tree (`lib/**` of qdrant: 18 MB parsed for a 1 MB actix crate)
    # because the root package lists the dependency.
    private def path_under_crate_roots?(path : String, roots : Set(String)) : Bool
      return false if roots.empty?

      expanded = Noir::PathScope.expand(path)
      dir = File.dirname(expanded)
      owner = @crate_owner_memo_mutex.synchronize do
        @crate_owner_memo[dir] ||= nearest_manifest_dir(dir)
      end
      return roots.includes?(owner) unless owner.empty?

      roots.any? { |root| Noir::PathScope.under_normalized_root?(expanded, root) }
    end

    @crate_owner_memo = Hash(String, String).new
    @crate_owner_memo_mutex = Mutex.new

    # The closest ancestor (or `dir` itself) holding a scanned `Cargo.toml`;
    # empty when there is none.
    private def nearest_manifest_dir(dir : String) : String
      manifests = cargo_package_dirs
      current = dir
      loop do
        return current if manifests.includes?(current)
        parent = File.dirname(current)
        return "" if parent == current
        current = parent
      end
    end

    # Workspace test crates are named after the convention without being
    # the literal `tests/` segment: `rwf-tests`, `tests-fuzz`,
    # `playwright-tests`, `suspense_tests`. Plural `tests` needs a `-`/`_`
    # delimiter so `contests/` and `latest/` stay out; singular `test-app`
    # / `test_only` are deliberately not matched. `e2e` / `playwright` count
    # only as the whole segment, optionally with a `-test(s)` / `_test(s)`
    # suffix: `e2e-encryption/` and `api/e2e_keys/` are Matrix-style
    # end-to-end *encryption* code and serve real routes. Applied to the
    # rooted scan-base-relative path, like the `/tests/` check.
    TEST_CRATE_DIR_RE = %r{/(?:[\w.-]+[-_])?tests(?:[-_][\w.-]+)?/|/(?:e2e|playwright)(?:[-_]tests?)?/}

    # Cargo convention: every `.rs` immediately under a crate's
    # `tests/` directory is an integration-test binary, never a
    # production endpoint. The `_test.rs` / `_tests.rs` suffix is
    # equally rigid for unit tests in sibling files. Framework
    # repos (rocket/Rocket's `core/codegen/tests/`, actix-web's
    # `actix-web-codegen/tests/`, poem's `poem-openapi/tests/`)
    # all park hundreds of route registrations under one of these
    # patterns. Promoted from `axum.cr#test_only_path?` (#1569) to
    # the shared engine so the rest of the Rust family benefits.
    #
    # Takes the scan-base-relative path (`Analyzer#base_relative_path`),
    # never the absolute one. Cargo's conventions are relative to the
    # crate, so matching the absolute path let a directory *above* the
    # scan base decide the answer: the same tree cloned into
    # `~/work/tests/myapp` reported 0 endpoints instead of 220.
    TEST_SOURCES = Noir::FileRole::Convention.new(:test, path: TEST_CRATE_DIR_RE, name: /(?:\Atests|_tests?)\.rs\z/)

    def self.test_path?(relative_path : String) : Bool
      Noir::FileRole.classify(relative_path, Noir::FileRole::CARGO_HARNESSES, TEST_SOURCES).test?
    end

    # Shared source-only scanner: all Rust adapters use byte-stable regions,
    # including adapters that also parse this source with tree-sitter.
    def self.collect_cfg_test_regions(source : String) : Array(Tuple(Int32, Int32))
      Noir::RustCfg.test_regions(source)
    end

    def self.inside_test_region?(node : LibTreeSitter::TSNode, regions : Array(Tuple(Int32, Int32))) : Bool
      return false if regions.empty?
      start_byte = LibTreeSitter.ts_node_start_byte(node).to_i
      test_region_contains_byte?(start_byte, regions)
    end

    def self.test_region_contains_byte?(byte : Int32, regions : Array(Tuple(Int32, Int32))) : Bool
      Noir::RustCfg.region_contains_byte?(byte, regions)
    end

    protected def attach_rust_callees(endpoint : Endpoint, callees : Array(Noir::RustCalleeExtractor::Entry))
      Noir::RustCalleeExtractor.attach_to(endpoint, callees)
    end

    # ---- Shared tree-sitter walking helpers -----------------------------
    #
    # These were 47 byte-identical private copies across the ten Rust
    # framework adapters. They are `protected`, so an adapter that needs
    # different behaviour still overrides — and three do, deliberately:
    #
    #   * `warp#call_function_text` returns text only for a
    #     `scoped_identifier`, nil otherwise.
    #   * `axum#build_function_index` is an overload pair that tracks
    #     module scope while descending.
    #   * `actix_web#find_paired_function` differs from the shape below.
    #
    # Those three keep their own versions; Crystal dispatches to the
    # subclass, so the helpers here that call them (`each_routing_pair` →
    # `find_paired_function`, `build_function_index` → `walk`) still get
    # the adapter's behaviour.

    # `:name` segments as path params. Adapters whose router spells
    # params differently (`{name}`, `<name>`) override.
    protected def extract_path_params(route : String, endpoint : Endpoint)
      Noir::URLPath.add_params(endpoint, route, Noir::URLPath::COLON_WORD)
    end

    protected def ensure_leading_slash(route_path : String) : String
      route_path.starts_with?("/") ? route_path : "/#{route_path}"
    end

    # First identifier / scoped-path argument of a call, used as the
    # handler name. `get(create_user)` → `create_user`,
    # `get(html::pages::login)` → `html::pages::login`.
    protected def first_identifier_argument(call : LibTreeSitter::TSNode, source : String) : String?
      args = Noir::TreeSitter.field(call, "arguments")
      return unless args
      Noir::TreeSitter.each_named_arg(args) do |child|
        case Noir::TreeSitter.rust_node_type(child)
        when "identifier", "scoped_identifier"
          return Noir::TreeSitter.node_text(child, source)
        end
      end
      nil
    end

    # Yield `node` and every named descendant, depth-first. Keep the same
    # bound as the routing-pair walk so deeply nested generated input cannot
    # exhaust the fiber stack and abort the full scan.
    protected def walk(node : LibTreeSitter::TSNode, depth : Int32 = 0, &block : LibTreeSitter::TSNode ->)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH
      block.call(node)
      Noir::TreeSitter.each_named_child(node) do |child|
        walk(child, depth + 1, &block)
      end
    end

    # The first named child of `node` whose type is `type`.
    protected def find_named_child(node : LibTreeSitter::TSNode, type : String) : LibTreeSitter::TSNode?
      Noir::TreeSitter.each_named_child(node) do |child|
        return child if Noir::TreeSitter.rust_node_type(child) == type
      end
      nil
    end

    # `function_name => function_item` for unambiguous names, plus
    # `module::function_name` keys for functions inside inline modules.
    # Selecting the first bare-name match across inline modules can attach
    # another handler's params and callees to a route, so duplicate names are
    # omitted.
    protected def build_function_index(root : LibTreeSitter::TSNode,
                                       source : String,
                                       test_regions : Array(Tuple(Int32, Int32)) = [] of Tuple(Int32, Int32)) : Hash(String, LibTreeSitter::TSNode)
      index = {} of String => LibTreeSitter::TSNode
      ambiguous = Set(String).new
      scoped_ambiguous = Set(String).new
      collect_function_index(root, [] of String, false, source, test_regions, index, ambiguous, scoped_ambiguous)
      index
    end

    private def collect_function_index(node : LibTreeSitter::TSNode,
                                       scope : Array(String),
                                       inside_function : Bool,
                                       source : String,
                                       test_regions : Array(Tuple(Int32, Int32)),
                                       index : Hash(String, LibTreeSitter::TSNode),
                                       ambiguous : Set(String),
                                       scoped_ambiguous : Set(String),
                                       depth : Int32 = 0) : Nil
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH

      case Noir::TreeSitter.rust_node_type(node)
      when "function_item"
        unless RustEngine.inside_test_region?(node, test_regions)
          if name_node = Noir::TreeSitter.field(node, "name")
            name = Noir::TreeSitter.node_text(name_node, source)
            unless ambiguous.includes?(name)
              if index.has_key?(name)
                index.delete(name)
                ambiguous << name
              else
                index[name] = node
              end
            end

            if !scope.empty? && !inside_function
              scoped_name = (scope + [name]).join("::")
              unless scoped_ambiguous.includes?(scoped_name)
                if index.has_key?(scoped_name)
                  index.delete(scoped_name)
                  scoped_ambiguous << scoped_name
                else
                  index[scoped_name] = node
                end
              end
            end
          end
        end
        Noir::TreeSitter.each_named_child(node) do |child|
          collect_function_index(child, scope, true, source, test_regions, index, ambiguous, scoped_ambiguous, depth + 1)
        end
      when "mod_item"
        name_node = Noir::TreeSitter.field(node, "name")
        body = Noir::TreeSitter.field(node, "body")
        if name_node && body
          module_name = Noir::TreeSitter.node_text(name_node, source)
          collect_function_index(body, scope + [module_name], inside_function, source, test_regions, index, ambiguous, scoped_ambiguous, depth + 1)
        end
      else
        Noir::TreeSitter.each_named_child(node) do |child|
          collect_function_index(child, scope, inside_function, source, test_regions, index, ambiguous, scoped_ambiguous, depth + 1)
        end
      end
    end

    protected def local_function_ref(ref : String) : String
      ref.gsub(/\s+/, "")
    end

    # 1-based line of a method call's name. A chained call node starts at
    # the chain's first token, so `Router::new()\n.route("/a", …)\n.route("/b", …)`
    # would put every route on the `Router::new()` line.
    protected def call_line(call : LibTreeSitter::TSNode) : Int32
      fn_node = Noir::TreeSitter.field(call, "function")
      if fn_node && Noir::TreeSitter.rust_node_type(fn_node) == "field_expression" && (field = Noir::TreeSitter.field(fn_node, "field"))
        return Noir::TreeSitter.node_start_row(field) + 1
      end
      Noir::TreeSitter.node_start_row(call) + 1
    end

    # The callee text of a `call_expression` (`foo`, `Bar::baz`, …).
    protected def call_function_text(call : LibTreeSitter::TSNode, source : String) : String?
      fn_node = Noir::TreeSitter.field(call, "function")
      return unless fn_node
      Noir::TreeSitter.node_text(fn_node, source)
    end

    # Walk `node`'s children at every depth and yield `(attribute_item,
    # function_item)` pairs where the attribute immediately precedes
    # the function (skipping intermediate attribute_items and doc
    # comments). This matches how `#[get(...)] async fn handler` is
    # laid out in the AST — both are top-level siblings, not parent /
    # child.
    # `depth` bounds the descent. The recursive call sits *outside* the
    # `each_named_child` block (children are materialised first so
    # `find_paired_function` can look ahead), so the depth guard inside
    # `each_named_child` has already unwound by the time we recurse and
    # cannot see this walk. A `.rs` file nesting thousands of blocks deep
    # — generated code, or a hand-built stress case — would otherwise run
    # the fiber stack out, and a stack overflow aborts the process rather
    # than failing the one file.
    protected def each_routing_pair(node : LibTreeSitter::TSNode, depth : Int32 = 0, &block : LibTreeSitter::TSNode, LibTreeSitter::TSNode ->)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH

      named = [] of LibTreeSitter::TSNode
      Noir::TreeSitter.each_named_child(node) { |c| named << c }
      named.each_with_index do |child, idx|
        if Noir::TreeSitter.rust_node_type(child) == "attribute_item"
          pair_function = find_paired_function(named, idx + 1)
          block.call(child, pair_function) if pair_function
        end
        each_routing_pair(child, depth + 1, &block)
      end
    end

    # The `function_item` that `named[start...]` leads to, skipping further
    # attributes and comments. Anything else means the attribute does not
    # decorate a function, so there is no pair.
    protected def find_paired_function(named : Array(LibTreeSitter::TSNode), start : Int32) : LibTreeSitter::TSNode?
      (start...named.size).each do |i|
        next_node = named[i]
        case Noir::TreeSitter.rust_node_type(next_node)
        when "function_item"
          return next_node
        when "attribute_item", "line_comment", "block_comment"
          next
        else
          return
        end
      end
      nil
    end

    # Most consumers treat an empty literal as absent. Actix also uses
    # empty paths to register at the scope root and reads those directly.
    protected def string_content(node : LibTreeSitter::TSNode, source : String) : String?
      Noir::RustStringLiteral.from_node(node, source).try(&.presence)
    end

    protected def string_literal_content(node : LibTreeSitter::TSNode, source : String) : String?
      16.times do
        case Noir::TreeSitter.rust_node_type(node)
        when "string_literal", "raw_string_literal"
          return string_content(node, source)
        when "reference_expression"
          node = Noir::TreeSitter.field(node, "value") || return
        when "parenthesized_expression"
          node = Noir::TreeSitter.first_named_arg(node) || return
        when "call_expression"
          fn = Noir::TreeSitter.field(node, "function") || return
          return unless Noir::TreeSitter.rust_node_type(fn) == "field_expression"
          field = Noir::TreeSitter.field(fn, "field") || return
          return unless Noir::TreeSitter.node_text(field, source).in?("to_owned", "to_string", "as_str", "into")
          args = Noir::TreeSitter.field(node, "arguments") || return
          return if Noir::TreeSitter.first_named_arg(args)
          node = Noir::TreeSitter.field(fn, "value") || return
        else
          return
        end
      end
      nil
    end

    # `string_literal_content` that also reads a path naming a `&str`
    # constant (`API_PREFIX`, `consts::API_PREFIX`, an imported or renamed
    # one) through `resolve_rust_item`, following `const A: &str = B;`.
    # A constant it cannot pin down (a macro value, an associated const,
    # one outside the scan, one a block or inline `mod` may shadow) is nil.
    protected def resolve_rust_str(node : LibTreeSitter::TSNode, source : String, from_path : String) : String?
      case Noir::TreeSitter.rust_node_type(node)
      when "string_literal", "raw_string_literal"
        string_content(node, source)
      when "parenthesized_expression", "reference_expression", "call_expression"
        string_literal_content(node, source)
      when "identifier", "scoped_identifier"
        ref = Noir::TreeSitter.node_text(node, source).gsub(/\s+/, "")
        # In a local macro body $crate is the defining crate, never a
        # caller-provided variable. Leave every other metavariable opaque.
        ref = ref.lchop('$') if ref.starts_with?("$crate::")
        return if rust_block_scoped?(node, ref.lchop("::").partition("::")[0], source)
        rust_const_str(ref, from_path, 0)
      end
    end

    RUST_CONST_ALIAS_MAX_DEPTH = 16

    private def rust_const_str(ref : String, from_path : String, depth : Int32) : String?
      return if depth > RUST_CONST_ALIAS_MAX_DEPTH
      file, leaf = resolve_rust_item(ref, from_path, RustItemKind::Const) || return
      value = rust_imports(file).consts[leaf]
      value.alias ? rust_const_str(value.text, file, depth + 1) : value.text.presence
    end

    # Whether an enclosing block or inline `mod` may bind `head` differently
    # from the file's top level (a local `const`, `static`, `use` or `mod`).
    private def rust_block_scoped?(node : LibTreeSitter::TSNode, head : String, source : String) : Bool
      word = nil.as(Regex?)
      while parent = Noir::TreeSitter.parent(node)
        case Noir::TreeSitter.rust_node_type(parent)
        when "mod_item"
          return true
        when "block"
          Noir::TreeSitter.each_named_child(parent) do |item|
            case Noir::TreeSitter.rust_node_type(item)
            when "const_item", "static_item", "use_declaration", "mod_item"
              text = Noir::TreeSitter.node_text(item, source)
              next unless text.includes?(head)
              word ||= /\b#{Regex.escape(head)}\b/
              return true if text.matches?(word)
            end
          end
        end
        node = parent
      end
      false
    end

    # A format template, a handler's response body or a route inside a
    # scope closure is not the path. Only unwrap transparent expressions.
    protected def first_string_arg(args : LibTreeSitter::TSNode?, source : String) : String?
      return unless args
      first = Noir::TreeSitter.first_named_arg(args) || return
      string_literal_content(first, source)
    end

    # The `Handler` for a resolved `function_item`: its name and the line of
    # that name (the `fn` line, past any attributes or doc comments stacked
    # above it). `Endpoint` is a struct, so callers assign the result.
    protected def rust_handler(function : LibTreeSitter::TSNode, source : String, path : String) : Handler?
      name = Noir::TreeSitter.field(function, "name") || return
      Handler.new(Noir::TreeSitter.node_text(name, source), path, Noir::TreeSitter.node_start_row(name) + 1)
    end

    # The top-level `function_item` whose name sits on `line` (1-based), the
    # definition `resolve_rust_fn` reports. Picking by line, not by name,
    # keeps a same-named impl method or cfg twin from standing in for it.
    protected def top_level_fn_at(root : LibTreeSitter::TSNode, line : Int32) : LibTreeSitter::TSNode?
      Noir::TreeSitter.each_named_child(root) do |item|
        next unless Noir::TreeSitter.rust_node_type(item) == "function_item"
        name_node = Noir::TreeSitter.field(item, "name") || next
        return item if Noir::TreeSitter.node_start_row(name_node) + 1 == line
      end
      nil
    end

    # `rust_handler` for a builder-registered handler name looked up in the
    # same file's `build_function_index`. Qualified references use their
    # complete inline module path to avoid matching a different leaf name.
    protected def local_handler(name : String, function_index : Hash(String, LibTreeSitter::TSNode),
                                source : String, path : String) : Handler?
      function = function_index[local_function_ref(name)]? || return
      rust_handler(function, source, path)
    end

    # Route and metadata passes must use the same byte coordinates.
    protected def rust_source(file : String) : String
      read_file_content(file)
    end

    STRUCT_DECL_RE = /\bstruct\s+([A-Za-z_]\w*)/

    record RustTypeAliases, names : Set(String), targets : Hash(String, String)

    @struct_decl_files : Hash(String, Array(String))?
    @struct_fields_by_file = {} of String => Hash(String, Noir::RustStructFields::Shape)
    @rust_type_aliases_by_file = {} of String => RustTypeAliases
    @struct_index_mutex = Mutex.new

    # A struct's wire field names. `complete` is false when a
    # `#[serde(flatten)]` field's type could not be read (an enum, a map
    # catch-all, an external type): the body carries more than `names`.
    record WireFields, names : Array(String), complete : Bool

    # Wire fields of the named-field struct `name` (see
    # `Noir::RustStructFields`), as seen from `from_path`. The definition in
    # `from_path` wins; otherwise every same-crate definition must agree, so
    # two unrelated `struct Data`s in one crate resolve to nothing rather
    # than to the wrong one.
    protected def rust_struct_fields(name : String, from_path : String) : WireFields?
      struct_fields_named(name, from_path, 0)
    end

    private def struct_fields_named(name : String, from_path : String, depth : Int32) : WireFields?
      files = @struct_index_mutex.synchronize { struct_decl_files[name]?.try(&.dup) } || return
      return expanded_struct_fields(from_path, name, depth) if files.includes?(from_path)
      scope = crate_scope_for(from_path)
      found = files.select { |f| crate_scope_for(f) == scope && struct_shape(f, name) }
        .map { |f| expanded_struct_fields(f, name, depth) }.uniq!
      found.size == 1 ? found.first : nil
    end

    # Fields of the struct `ref` names from `from_path`: through the file's
    # imports, else (a bare name nothing imports, e.g. via a glob) a
    # same-crate name with one definition. A type imported from outside the
    # scan is unknown.
    private def struct_ref_fields(ref : String, from_path : String, depth : Int32,
                                  alias_chain : Set(String) = Set(String).new) : WireFields?
      if found = resolve_rust_item(ref, from_path, RustItemKind::Struct)
        return expanded_struct_fields(found[0], found[1], depth)
      end
      if found = resolve_rust_item(ref, from_path, RustItemKind::TypeAlias)
        key = "#{found[0]}\0#{found[1]}"
        return if alias_chain.size >= MAX_TYPE_ALIAS_DEPTH || alias_chain.includes?(key)
        target = rust_type_aliases_of_file(found[0]).targets[found[1]]? || return
        chain = alias_chain.dup
        chain << key
        return struct_ref_fields(target, found[0], depth, chain)
      end
      return if ref.includes?("::") || rust_imported?(ref, from_path)
      struct_fields_named(ref, from_path, depth)
    end

    MAX_FLATTEN_DEPTH    = 4
    MAX_TYPE_ALIAS_DEPTH = 8
    FLATTEN_TYPE_RE      = /\A(?:Option\s*<\s*)?((?:[A-Za-z_]\w*::)*[A-Za-z_]\w*)\s*(?:[<>]|\z)/

    # `leaf`'s fields in `file`, each `#[serde(flatten)]` field replaced by
    # its type's fields (the type resolved from `file`). A flattened type
    # that is not a readable struct leaves the result incomplete, so the
    # caller adds its placeholder instead of claiming the list is whole.
    private def expanded_struct_fields(file : String, leaf : String, depth : Int32) : WireFields?
      shape = struct_shape(file, leaf) || return
      return WireFields.new(shape.fields, true) if shape.flattened.empty?
      names = shape.fields.dup
      complete = true
      shape.flattened.each do |type|
        inner = depth < MAX_FLATTEN_DEPTH ? type.match(FLATTEN_TYPE_RE).try { |m| struct_ref_fields(m[1], file, depth + 1) } : nil
        complete = false unless inner && inner.complete
        inner.try &.names.each { |field| names << field unless names.includes?(field) }
      end
      WireFields.new(names, complete)
    end

    # Extractor => {param location, name used when its type's fields are unknown}.
    EXTRACTOR_KINDS = {"Query" => {"query", "query"}, "Json" => {"json", "body"}, "Form" => {"form", "form"}}

    # The type an extractor decodes into, when it is a plain (possibly
    # module-qualified, possibly generic) name: `Json<CreatePost>`,
    # `web::Query<api::Params>`, `Json<Record<Data>>`, deserr's
    # `AwebJson<T, E>` / `AwebQueryParameter<T, E>`. `Json<Vec<T>>` is a
    # JSON array of `T`, so its params are `T`'s fields.
    EXTRACTOR_TARGET_RES = EXTRACTOR_KINDS.keys.to_h do |kind|
      name = kind == "Form" ? "(?:Multipart)?Form" : kind
      {kind, /(?<!\w)(?:Aweb)?#{name}(?:Parameter)?\s*<\s*(?:(?:(?:std::)?vec::)?Vec\s*<\s*)?((?:[A-Za-z_]\w*::)*[A-Za-z_]\w*)\s*[<>,]/}
    end

    # Push the params a `kind` extractor parameter (its source `text`)
    # reads: the wire field names of the type it decodes into, resolved from
    # `path` (a field-less struct reads none), else the generic placeholder.
    # `generics` are the handler fn's own type parameters: `Json<T>` under
    # `fn h<T: DeserializeOwned>` names no struct.
    protected def push_extractor_params(text : String, kind : String, endpoint : Endpoint, path : String?,
                                        generics : Array(String) = [] of String)
      location, placeholder = EXTRACTOR_KINDS[kind]
      fields = path ? extractor_fields(text, kind, path, generics) : nil
      fields.try &.names.each { |name| endpoint.push_param(Param.new(name, "", location)) }
      endpoint.push_param(Param.new(placeholder, "", location)) unless fields && fields.complete
    end

    private def extractor_fields(text : String, kind : String, path : String, generics : Array(String)) : WireFields?
      type = text.match(EXTRACTOR_TARGET_RES[kind]).try(&.[1]) || return
      return if generics.includes?(type)
      struct_ref_fields(type, path, 0)
    end

    # Names of a fn item's type parameters (`fn h<T: X, U>` => T, U).
    protected def fn_type_param_names(function : LibTreeSitter::TSNode, source : String) : Array(String)
      names = [] of String
      params = Noir::TreeSitter.field(function, "type_parameters") || return names
      Noir::TreeSitter.each_named_child(params) do |param|
        node = Noir::TreeSitter.rust_node_type(param) == "type_identifier" ? param : (Noir::TreeSitter.field(param, "left") || Noir::TreeSitter.field(param, "name"))
        names << Noir::TreeSitter.node_text(node, source) if node
      end
      names
    end

    private def struct_decl_files : Hash(String, Array(String))
      @struct_decl_files ||= begin
        index = {} of String => Array(String)
        get_files_by_extension(".rs").each do |file|
          next if RustEngine.test_path?(base_relative_path(file))
          read_file_content(file).scan(STRUCT_DECL_RE) do |m|
            list = (index[m[1]] ||= [] of String)
            list << file unless list.includes?(file)
          end
        end
        index
      end
    end

    # ---- Cross-file item resolution -------------------------------------
    #
    # A route names its handler the way the routing file sees it:
    # `.to(create_post)` after `use my_api::post::create::create_post;`,
    # `.to(handlers::get_post)`, `.to(crate::api::list)`. These resolve that
    # name through the file's `use` imports, `crate` / `self` / `super`,
    # child modules (`foo.rs` / `foo/mod.rs`) and the scan's workspace crates
    # (`[package]` / `[lib]` name in `Cargo.toml`) to the file that defines
    # it, following `pub use` re-exports. A name that does not resolve to a
    # definition in a scanned file resolves to nil, never to a guess.

    @rust_rs_files : Hash(String, String)?
    @rust_crate_roots : Tuple(Hash(String, String), Set(String))?
    @rust_imports_by_file = {} of String => Noir::RustUseImports::Imports
    @rust_resolve_mutex = Mutex.new
    @rust_resolve_memo = {} of Tuple(RustItemKind, String, String) => Tuple(String, String)?

    enum RustItemKind
      Fn
      Struct
      TypeAlias
      DeclaredType
      Const
      Table
    end

    # `{file, fn name, line}` of the top-level fn `ref` names from `from_path`.
    protected def resolve_rust_fn(ref : String, from_path : String) : Tuple(String, String, Int32)?
      found = resolve_rust_item(ref, from_path, RustItemKind::Fn) || return
      file, leaf = found
      {file, leaf, rust_imports(file).fns[leaf].line}
    end

    protected def resolve_rust_type(ref : String, from_path : String) : Tuple(String, String)?
      resolve_rust_item(ref, from_path, RustItemKind::DeclaredType)
    end

    # The imports pass already located this unambiguous top-level item.
    # Parse only that function, even if a module contains hundreds of
    # handlers. Keep all borrowed nodes inside the parse callback.
    protected def with_rust_function(file : String, name : String, line : Int32, &)
      span = rust_imports(file).fns[name]? || return
      return unless span.line == line
      source = read_file_content(file).byte_slice(span.start, span.size)
      Noir::TreeSitter.parse_rust(source) do |root|
        item = top_level_fn_at(root, line - span.row) || next
        ident = Noir::TreeSitter.field(item, "name") || next
        next unless Noir::TreeSitter.node_text(ident, source).lchop("r#") == name
        yield item, source, span.row
      end
    end

    # Whether `from_path` brings `name` in with an explicit `use`. A type
    # imported that way and still unresolved comes from outside the scan,
    # so a same-named struct of the scan must not stand in for it.
    protected def rust_imported?(name : String, from_path : String) : Bool
      from = scanned_rust_path(from_path) || return false
      imports = rust_imports(from)
      imports.names.has_key?(name) || imports.ambiguous.includes?(name)
    end

    private def struct_shape(file : String, name : String) : Noir::RustStructFields::Shape?
      cached = @struct_index_mutex.synchronize { @struct_fields_by_file[file]? }
      return cached[name]? if cached
      source = rust_source(file)
      # A glob re-export can probe many files for one type. A miss for
      # this name says nothing about other types, so do not cache it.
      return unless source.includes?(name)
      fields = source.includes?("struct") ? Noir::RustStructFields.parse(source) : {} of String => Noir::RustStructFields::Shape
      @struct_index_mutex.synchronize { (@struct_fields_by_file[file] ||= fields)[name]? }
    end

    # Top-level type aliases whose target is a plain type path. Keep every
    # declared name so an unsupported or ambiguous alias cannot fall back to
    # a same-named struct elsewhere in the crate.
    private def rust_type_aliases_of_file(file : String) : RustTypeAliases
      cached = @struct_index_mutex.synchronize { @rust_type_aliases_by_file[file]? }
      return cached if cached

      names = Set(String).new
      targets = {} of String => String
      ambiguous = Set(String).new
      source = rust_source(file)
      unless source.includes?("type")
        return @struct_index_mutex.synchronize { @rust_type_aliases_by_file[file] ||= RustTypeAliases.new(names, targets) }
      end
      Noir::TreeSitter.parse_rust(source) do |root|
        crate_is_test_only = false
        Noir::TreeSitter.each_named_child(root) do |item|
          next unless Noir::TreeSitter.rust_node_type(item) == "inner_attribute_item"
          crate_is_test_only ||= Noir::RustCfg.test_only_attribute?(Noir::TreeSitter.node_text(item, source))
        end
        next if crate_is_test_only

        attrs = [] of String
        Noir::TreeSitter.each_named_child(root) do |item|
          item_type = Noir::TreeSitter.rust_node_type(item)
          if item_type == "attribute_item"
            attrs << Noir::TreeSitter.node_text(item, source)
            next
          end
          next if item_type == "line_comment" || item_type == "block_comment"
          item_attrs = attrs
          attrs = [] of String
          next unless item_type == "type_item"
          next if item_attrs.any? { |attr| Noir::RustCfg.test_only_attribute?(attr) }

          name_node = Noir::TreeSitter.field(item, "name") || next
          name = Noir::TreeSitter.node_text(name_node, source).lchop("r#")
          names << name
          type_node = Noir::TreeSitter.field(item, "type") || next
          unless Noir::TreeSitter.rust_node_type(type_node).in?("type_identifier", "scoped_type_identifier")
            targets.delete(name)
            ambiguous << name
            next
          end
          target = Noir::TreeSitter.node_text(type_node, source).gsub(/\s+/, "")
          next if ambiguous.includes?(name)
          if (existing = targets[name]?) && existing != target
            targets.delete(name)
            ambiguous << name
          else
            targets[name] = target
          end
        end
      end
      aliases = RustTypeAliases.new(names, targets)
      @struct_index_mutex.synchronize { @rust_type_aliases_by_file[file] ||= aliases }
    end

    private def rust_defines?(kind : RustItemKind, file : String, leaf : String) : Bool
      case kind
      in .declared_type? then rust_imports(file).declared_types.includes?(leaf)
      in .fn?            then rust_imports(file).fns.has_key?(leaf)
      in .const?         then rust_imports(file).consts.has_key?(leaf)
      in .table?         then rust_imports(file).tables.has_key?(leaf)
      in .struct?        then !struct_shape(file, leaf).nil?
      in .type_alias?    then rust_type_aliases_of_file(file).names.includes?(leaf)
      end
    end

    # `{file, leaf}` of the item `ref` names from `from_path`, memoised per
    # `(kind, file, ref)`.
    private def resolve_rust_item(ref : String, from_path : String, kind : RustItemKind) : Tuple(String, String)?
      from = scanned_rust_path(from_path) || return
      key = {kind, from, ref}
      memo = @rust_resolve_mutex.synchronize { @rust_resolve_memo.has_key?(key) ? {@rust_resolve_memo[key]} : nil }
      return memo[0] if memo
      found = resolve_rust_ref(ref, from, kind, Set(String).new)
      @rust_resolve_mutex.synchronize { @rust_resolve_memo[key] = found }
      found
    end

    # Bound on the `(file, name)` steps one resolution may take; a cyclic
    # re-export graph (`pub use super::*` both ways) visits each step once.
    RUST_RESOLVE_MAX_STEPS = 512

    private def resolve_rust_ref(ref : String, from : String, kind : RustItemKind,
                                 visited : Set(String)) : Tuple(String, String)?
      return unless visit?(visited, "#{from}\0#{ref}")
      parts = ref.gsub(/\s+/, "").split("::", remove_empty: true)
      parts.map!(&.lchop("r#")) if ref.includes?('#')
      return if parts.empty?
      imports = rust_imports(from)
      if parts.size == 1
        leaf = parts[0]
        return {from, leaf} if rust_defines?(kind, from, leaf)
        return if kind.fn? && imports.ambiguous_fns.includes?(leaf)
        return if kind.table? && imports.ambiguous.includes?(leaf)
        if (full = imports.names[leaf]?) && full != leaf
          return resolve_rust_path(full.split("::"), from, kind, visited)
        end
        imports.globs.each do |glob|
          if found = resolve_rust_path(glob.split("::") + [leaf], from, kind, visited)
            return found
          end
        end
        return
      end
      # In `mod search; pub use search::search;` the function and module
      # coexist. A path prefix still names the module, even on re-export.
      if !RUST_PATH_ROOTS.includes?(parts[0]) && !imports.mods.includes?(parts[0]) && (full = imports.names[parts[0]]?)
        parts = full.split("::") + parts[1..]
      end
      resolve_rust_path(parts, from, kind, visited)
    end

    private def visit?(visited : Set(String), key : String) : Bool
      return false if visited.size >= RUST_RESOLVE_MAX_STEPS
      visited.add?(key)
    end

    RUST_PATH_ROOTS = {"crate", "self", "super"}

    private def resolve_rust_path(parts : Array(String), from : String, kind : RustItemKind,
                                  visited : Set(String)) : Tuple(String, String)?
      return if parts.size < 2
      rest = parts.map(&.lchop("r#"))
      head = rest.shift
      module_file = case head
                    when "crate" then rust_crate_root_of(from)
                    when "self"  then from
                    when "super" then rust_parent_module(from)
                    else              rust_child_module(from, head) || rust_crate_roots[0]["#{crate_scope_for(from)}\0#{head}"]?
                    end
      return unless module_file
      while rest.first? == "super"
        rest.shift
        module_file = rust_parent_module(module_file) || return
      end
      leaf = rest.pop? || return
      rest.each_with_index do |segment, index|
        if child = rust_child_module(module_file, segment)
          module_file = child
          next
        end

        # A facade can rename a module, not just the final item. Resolve
        # the remaining path in the exporting module's scope. Bound cycles
        # even when each alias expansion would grow the suffix.
        imports = rust_imports(module_file)
        return if imports.ambiguous.includes?(segment) || imports.mods.includes?(segment)
        return unless visit?(visited, "#{module_file}\0module\0#{segment}")
        suffix = (rest[(index + 1)..] + [leaf]).join("::")
        if imports.pub_names.includes?(segment) && (full = imports.names[segment]?)
          return resolve_rust_ref("#{full}::#{suffix}", module_file, kind, visited)
        end
        candidate = nil
        imports.pub_globs.each do |glob|
          found = resolve_rust_ref("#{glob}::#{segment}::#{suffix}", module_file, kind, visited) || next
          return if candidate && candidate != found
          candidate = found
        end
        return candidate
      end
      return {module_file, leaf} if rust_defines?(kind, module_file, leaf)
      return unless visit?(visited, "#{module_file}\0#{leaf}")

      # `pub use x::leaf;` / `pub use x::*;` re-exports from that module.
      imports = rust_imports(module_file)
      return if kind.fn? && imports.ambiguous_fns.includes?(leaf)
      return if kind.table? && imports.ambiguous.includes?(leaf)
      if imports.pub_names.includes?(leaf) && (full = imports.names[leaf]?)
        if found = resolve_rust_ref(full, module_file, kind, visited)
          return found
        end
      end
      imports.pub_globs.each do |glob|
        if found = resolve_rust_ref("#{glob}::#{leaf}", module_file, kind, visited)
          return found
        end
      end
      nil
    end

    protected def rust_imports(file : String, source : String? = nil) : Noir::RustUseImports::Imports
      cached = @rust_resolve_mutex.synchronize { @rust_imports_by_file[file]? }
      return cached if cached
      imports = parse_rust_imports(file, source || rust_source(file))
      @rust_resolve_mutex.synchronize { @rust_imports_by_file[file] ||= imports }
    end

    # Adapters can collect owned metadata while the import tree is live.
    protected def parse_rust_imports(file : String, source : String) : Noir::RustUseImports::Imports
      Noir::RustUseImports.parse(source)
    end

    # Registered paths are usually already absolute and normalized.
    private def scanned_rust_path(path : String) : String?
      files = rust_rs_files
      files[path]? || files[Noir::PathScope.expand(path)]?
    end

    # Expanded path => scanned path of every `.rs` file in the scan.
    private def rust_rs_files : Hash(String, String)
      @rust_resolve_mutex.synchronize do
        @rust_rs_files ||= get_files_by_extension(".rs").to_h { |f| {Noir::PathScope.expand(f), f} }
      end
    end

    # The directory a module file's child modules live in: `src/` for a crate
    # root or `mod.rs`, `src/foo/` for `src/foo.rs`.
    private def rust_module_dir(file : String) : String
      expanded = Noir::PathScope.expand(file)
      base = File.basename(expanded, ".rs")
      dir = File.dirname(expanded)
      return dir if base == "mod" || rust_crate_root?(expanded)
      File.join(dir, base)
    end

    # `#[path = "…"] mod name;` decides the file when present (relative to
    # the declaring file's directory); else `name.rs` / `name/mod.rs`.
    private def rust_child_module(file : String, name : String) : String?
      if path = rust_imports(file).mod_paths[name]?
        return rust_rs_files[Noir::PathScope.expand(File.join(File.dirname(Noir::PathScope.expand(file)), path))]?
      end
      dir = rust_module_dir(file)
      rust_rs_files[File.join(dir, "#{name}.rs")]? || rust_rs_files[File.join(dir, name, "mod.rs")]?
    end

    private def rust_parent_module(file : String) : String?
      expanded = Noir::PathScope.expand(file)
      return if rust_crate_root?(expanded)
      dir = File.dirname(expanded)
      dir = File.dirname(dir) if File.basename(expanded) == "mod.rs"
      {File.join(dir, "mod.rs"), File.join(dir, "lib.rs"), File.join(dir, "main.rs"), "#{dir}.rs"}.each do |candidate|
        next unless found = rust_rs_files[candidate]?
        return found if rust_module_dir(found) == dir
      end
      nil
    end

    # A multi-file Cargo example is its own crate. Its `mod web;` lives
    # next to examples/<name>/main.rs, outside the package's src/ tree.
    private def rust_example_root(dir : String) : String?
      examples = File.dirname(dir)
      return unless File.basename(examples) == "examples" && cargo_package_dirs.includes?(File.dirname(examples))
      rust_rs_files[File.join(dir, "main.rs")]?
    end

    private def rust_crate_root?(expanded : String) : Bool
      base = File.basename(expanded)
      if base == "lib.rs" || base == "main.rs"
        dir = File.dirname(expanded)
        return true if File.basename(dir) == "src" || (base == "main.rs" && rust_example_root(dir))
      end
      rust_crate_roots[1].includes?(expanded)
    end

    # The crate root `crate::` means in `file`: `main.rs` for `main.rs`
    # itself and for modules only `main.rs` declares, else `lib.rs`, else
    # `main.rs`.
    private def rust_crate_root_of(file : String) : String?
      expanded = Noir::PathScope.expand(file)
      return rust_rs_files[expanded]? if File.basename(expanded) == "main.rs" && rust_crate_root?(expanded)
      dir = File.dirname(expanded)
      manifests = cargo_manifest_dirs
      loop do
        if manifests.has_key?(dir)
          src = File.join(dir, "src")
          lib_root = rust_rs_files[File.join(src, "lib.rs")]?
          main_root = rust_rs_files[File.join(src, "main.rs")]?
          if lib_root && main_root && expanded.starts_with?("#{src}/")
            top = expanded[(src.size + 1)..].split('/').first.rchop(".rs")
            return main_root if rust_imports(main_root).mods.includes?(top) && !rust_imports(lib_root).mods.includes?(top)
          end
          return lib_root || main_root
        end
        if example = rust_example_root(dir)
          return example
        end
        parent = File.dirname(dir)
        return if parent == dir
        dir = parent
      end
    end

    CARGO_SECTION_RE = /^\s*\[([^\]]+)\]/
    CARGO_KEY_RE     = /^\s*(name|path)\s*=\s*"([^"]+)"/

    # `"<crate scope>\0<crate name>"` => crate root file for every scanned
    # `Cargo.toml` (a crate is named by `[lib] name` and `[package] name`,
    # `-` read as `_`), plus the set of those roots' expanded paths.
    private def rust_crate_roots : Tuple(Hash(String, String), Set(String))
      if cached = @rust_resolve_mutex.synchronize { @rust_crate_roots }
        return cached
      end
      files = rust_rs_files
      roots = {} of String => String
      cargo_manifest_index.manifests.each do |manifest|
        content = manifest.content
        dir = manifest.root
        section = ""
        names = [] of String
        lib_path = nil.as(String?)
        content.each_line do |line|
          if m = line.match(CARGO_SECTION_RE)
            section = m[1].strip
          elsif (section == "package" || section == "lib") && (m = line.match(CARGO_KEY_RE))
            if m[1] == "name"
              names << m[2].gsub('-', '_')
            elsif section == "lib"
              lib_path = m[2]
            end
          end
        end
        root = lib_path.try { |p| files[Noir::PathScope.expand(File.join(dir, p))]? } ||
               files[File.join(dir, "src", "lib.rs")]? || files[File.join(dir, "src", "main.rs")]?
        next unless root
        scope = crate_scope_for(manifest.path)
        names.uniq.each { |name| roots["#{scope}\0#{name}"] ||= root }
      end
      result = {roots, roots.values.map { |f| Noir::PathScope.expand(f) }.to_set}
      @rust_resolve_mutex.synchronize { @rust_crate_roots ||= result }
    end

    # Attach the 1-hop callees of `function`'s body to `endpoint`.
    protected def attach_handler_callees(function : LibTreeSitter::TSNode,
                                         source : String,
                                         path : String,
                                         endpoint : Endpoint)
      body = Noir::TreeSitter.field(function, "body")
      return unless body
      entries = Noir::RustCalleeExtractorTS.callees_in_body(body, source, path)
      attach_rust_callees(endpoint, entries)
    end

    private def candidate_module_paths(current_path : String, module_parts : Array(String)) : Array(String)
      return [] of String if module_parts.empty?

      base_dir, parts = module_base_dir(current_path, module_parts)
      return [] of String if parts.empty?

      module_path = parts.join("/")
      [
        File.join(base_dir, "#{module_path}.rs"),
        File.join(base_dir, module_path, "mod.rs"),
      ]
    end

    private def module_base_dir(current_path : String, module_parts : Array(String)) : Tuple(String, Array(String))
      first = module_parts.first
      rest = module_parts[1..]? || [] of String

      case first
      when "crate"
        {crate_src_dir(current_path), rest}
      when "self"
        {current_module_dir(current_path), rest}
      when "super"
        {File.dirname(current_module_dir(current_path)), rest}
      else
        {current_module_dir(current_path), module_parts}
      end
    end

    private def current_module_dir(current_path : String) : String
      File.dirname(current_path)
    end

    private def crate_src_dir(current_path : String) : String
      marker = "/src/"
      if idx = current_path.rindex(marker)
        current_path[0, idx + marker.size - 1]
      else
        File.dirname(current_path)
      end
    end

    # Canonical single module a `.rs` file is referred to by. A plain
    # `foo.rs` is module `foo`; `foo/mod.rs` is module `foo`. A crate root
    # (`src/main.rs` / `src/lib.rs`) has no module name of its own, so we key
    # it by the crate directory — this keeps the identically named
    # `examples/<x>/src/main.rs` roots of a framework example monorepo apart
    # instead of collapsing them all to a shared `src` pseudo-module.
    private def primary_module(path : String) : String
      base = File.basename(path, ".rs")
      dir = File.dirname(path)
      case base
      when "mod"
        File.basename(dir)
      when "lib", "main"
        parent = File.basename(dir)
        parent == "src" ? File.basename(File.dirname(dir)) : parent
      else
        base
      end
    end

    # Byte range + name of every fn, for mapping a route node back to the
    # builder fn that encloses it.
    private def build_fn_ranges(root : LibTreeSitter::TSNode, source : String) : Array(Tuple(Int32, Int32, String))
      ranges = [] of Tuple(Int32, Int32, String)
      walk(root) do |n|
        next unless Noir::TreeSitter.rust_node_type(n) == "function_item"
        name_node = Noir::TreeSitter.field(n, "name")
        next unless name_node
        s = LibTreeSitter.ts_node_start_byte(n).to_i
        e = LibTreeSitter.ts_node_end_byte(n).to_i
        ranges << {s, e, Noir::TreeSitter.node_text(name_node, source)}
      end
      ranges
    end
  end
end
