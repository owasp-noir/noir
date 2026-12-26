require "../../models/analyzer"
require "../../models/code_locator"
require "../../models/skipped_files"
require "../../models/openapi_coverage"
require "../../utils/control_chars"
require "uri"
require "../../utils/json"
require "yaml"
require "xml"
require "../../models/locator_keys"
require "../../utils/media_filter"
require "../../utils/spec_line_index"
require "../../utils/yaml"
require "./oas_security_access"
require "./spec_server_paths"

module Analyzer::Specification
  # A parsed specification document together with the path it was read from.
  #
  # A `$ref` is relative to the file that writes it, not to the document the
  # scan started from: once an operation has been pulled in from
  # `paths/activity/activities.yaml`, its
  # `../../openapi.yaml#/components/parameters/Fields` has to resolve from
  # *that* file's directory. A node carried across a file boundary therefore
  # has to carry its origin with it, which is precisely what passing the entry
  # root alone — all the analyzers needed while every ref was same-document —
  # cannot express.
  struct SpecDoc(T)
    getter root : T
    getter path : String

    def initialize(@root : T, @path : String)
    end
  end

  # Base for the specification-format analyzers (OpenAPI, Postman, HAR,
  # Terraform, k8s manifests, proxy exports, …).
  #
  # They do not walk the file tree the way the language engines do. The
  # detector recognises a document and pushes its path into `CodeLocator`
  # under a key, and the analyzer later drains that key. Forty-odd
  # analyzers each open-coded the same drain:
  #
  #     locator = CodeLocator.instance
  #     files = locator.all(Noir::LocatorKeys::OAS3_JSON)
  #     return @result unless files.is_a?(Array(String))
  #     files.each do |path|
  #       next unless File.exists?(path)
  #       begin
  #         ...
  #       rescue e
  #         @logger.debug "..."
  #         @logger.debug_sub e
  #       end
  #     end
  #
  # with just enough variation between copies that some dropped the
  # existence check, some dropped the per-file rescue (letting one
  # malformed document abort every remaining file for that analyzer), and
  # the log wording differed everywhere. `each_spec_file` is that drain,
  # once.
  abstract class SpecificationEngine < Analyzer
    include ServerPaths

    setter openapi_coverage : Noir::OpenAPICoverage?

    # Only entry documents contribute to coverage. Fragments resolved through
    # $ref never pass here. An empty paths map is still a successful read.
    protected def openapi_paths(doc : SpecDoc)
      paths = doc.root["paths"].as_h
      @openapi_coverage.try(&.record_document(doc.path))
      paths
    end

    # `scheme://host/…` and protocol-relative `//host/…` ref targets.
    REMOTE_REF = /\A(?:[A-Za-z][A-Za-z0-9+.\-]*:)?\/\//

    # Documents pulled in by a file `$ref`, keyed by expanded path. Directus's
    # 70 split path files hold 640 refs back into the entry document; without
    # this it would be parsed 640 times.
    #
    # A nil entry is a negative cache: a target that was missing, out of scope
    # or unparsable stays that way for the rest of the run, so a broken ref
    # costs one failed read rather than one per occurrence.
    @external_json_docs = {} of String => SpecDoc(JSON::Any)?
    @external_yaml_docs = {} of String => SpecDoc(YAML::Any)?
    @request_schema_json_cache = {} of String => ParamSchema?
    @request_schema_yaml_cache = {} of String => ParamSchema?
    @reported_refs = Set(String).new
    @real_ref_bases : Array(String)? = nil

    # A spec or config document inside a test tree is test input, a golden
    # output or a generated client proxy: it describes something the project
    # is tested against or consumes, not something it serves. Matched against
    # the scan-base-relative path, so a checkout that merely lives under a
    # directory with one of these names is unaffected.
    #
    # `TEST_TREE` holds the unambiguous markers and gates every key but the
    # client collections. `spec`/`specs`/`examples`/`samples` are deliberately
    # absent: real API descriptions live there.
    TEST_TREE = /\/(?:src\/(?:test|sbt-test|it|androidTest)|testdata|fixtures|__fixtures__|__snapshots__)\/|\.(?:verified|received)\.[^\/]+\z/i

    # Schema and definition documents are additionally gated on the generic
    # `test`/`tests` segments (and the `.Tests` .NET project directories),
    # which would be too broad for infra configs: `overlays/test` and
    # `deploy/test` hold real test-environment deployments. Visual Studio's
    # `Service References`/`Connected Services` folders hold the proxy of a
    # service the project consumes.
    SCHEMA_TEST_TREE = /\/(?:tests?|__tests__|e2e|test_data|service references|connected services)\/|\.(?:unit|integration|functional|e2e)?tests?\//i

    SCHEMA_KEYS = Set{
      Noir::LocatorKeys::SWAGGER_JSON.name, Noir::LocatorKeys::SWAGGER_YAML.name,
      Noir::LocatorKeys::OAS3_JSON.name, Noir::LocatorKeys::OAS3_YAML.name,
      Noir::LocatorKeys::ASYNCAPI_JSON.name, Noir::LocatorKeys::ASYNCAPI_YAML.name,
      Noir::LocatorKeys::OPENRPC_JSON.name, Noir::LocatorKeys::RAML_SPEC.name,
      Noir::LocatorKeys::GRAPHQL_SDL.name, Noir::LocatorKeys::GRAPHQL_OPERATION.name,
      Noir::LocatorKeys::GRPC_PROTO.name, Noir::LocatorKeys::WSDL_SPEC.name,
      Noir::LocatorKeys::THRIFT_IDL.name, Noir::LocatorKeys::SMITHY_SPEC.name,
      Noir::LocatorKeys::TYPESPEC_SPEC.name, Noir::LocatorKeys::ODATA_SPEC.name,
    }

    OAS_KEYS = Set{
      Noir::LocatorKeys::SWAGGER_JSON.name, Noir::LocatorKeys::SWAGGER_YAML.name,
      Noir::LocatorKeys::OAS3_JSON.name, Noir::LocatorKeys::OAS3_YAML.name,
    }

    # A client runtime file in an openapi-generator `FILES` manifest. Server
    # stubs list `api/openapi.yaml` too, but their templates do not emit these
    # (a custom one can: `base.ts`, `rest.py` and `client.go` are common names).
    GENERATED_CLIENT_FILE = /(?:\A|\/)(?:client\.go|configuration\.(?:go|rs)|api_client\.(?:py|rb)|rest\.py|ApiClient\.(?:java|kt|cs)|runtime\.ts|base\.ts)\z/

    # What only a server stub's manifest lists: a controller/handler/router/
    # server directory, Spring's `*ApiController`/`*ApiDelegate`/`*ApiService`
    # and the entry points of the go, python and spring server templates. It
    # outweighs the client runtime above. Deliberately no bare `Controller.*`,
    # `Application.*`, `server.*` or `app.*`: SDKs generate models by those
    # names (kubernetes `V1ReplicationController`, hcloud `models/server.rs`).
    GENERATED_SERVER_FILE = /(?:\A|\/)(?i:controllers?|handlers?|routers?|routes|servers?)\/|ApiController\.(?:java|kt)\z|Api(?:Delegate|Service(?:Impl)?)\.(?:java|kt|scala)\z|(?:\A|\/)(?:main\.go|routers\.go|__main__\.py|OpenApiGeneratorApplication\.java|OpenAPI2SpringBoot\.java)\z/

    # `generatorName` in the generator-cli config next to the manifest, and the
    # generators among them that build a server.
    GENERATOR_NAME   = /"generatorName"\s*:\s*"([^"]+)"/
    SERVER_GENERATOR = /\A(?:spring|aspnetcore|scalatra|jaxrs-.+|nodejs-.+)\z|-(?:server|spring|aspnetcore|flask|fastapi|aiohttp|laravel|lumen|slim4?|symfony|flight|axum|sinatra|rails|vertx-web|play-framework|finch|inflector|camel)\z/

    # Recorded requests and client collections kept under a test tree usually
    # exercise the real API, so they are never gated.
    CLIENT_COLLECTION_KEYS = Set{
      Noir::LocatorKeys::POSTMAN_JSON.name, Noir::LocatorKeys::BRUNO_BRU.name,
      Noir::LocatorKeys::INSOMNIA_JSON.name, Noir::LocatorKeys::INSOMNIA_YAML.name,
      Noir::LocatorKeys::HOPPSCOTCH_JSON.name, Noir::LocatorKeys::THUNDER_CLIENT_JSON.name,
      Noir::LocatorKeys::HTTP_FILE.name, Noir::LocatorKeys::HURL_FILE.name,
      Noir::LocatorKeys::HAR_PATH.name, Noir::LocatorKeys::BURP_SITEMAP.name,
      Noir::LocatorKeys::ZAP_SITES_TREE.name, Noir::LocatorKeys::CAIDO_JSON.name,
      Noir::LocatorKeys::MITMPROXY_PATH.name,
    }

    # Yield every registered path for `key`, skipping paths that no longer
    # resolve and containing per-file failures.
    #
    # The `File.exists?` check is load-bearing, not a leftover — but not for
    # the reason it used to be. It once compensated for these keys never
    # being cleared: a second scan in the same process saw the first scan's
    # registrations, and this guard was all that stopped them being read.
    # `LocatorKeys.reset` now drops them at the top of every detect pass, so
    # that is no longer what it is for.
    #
    # What remains: the detect→analyze window is real wall-clock time on a
    # large tree, and a file can be deleted or a build directory swept
    # inside it. Library callers driving `analysis_endpoints` directly, with
    # their own `Process`-lifetime keys, get no automatic reset by design.
    # And it is the containment boundary that keeps one vanished file from
    # becoming a logged read error in each of the 45 spec analyzers.
    #
    # Failures are contained per file: a malformed document is logged and
    # skipped so the remaining files for that analyzer still produce
    # endpoints.
    #
    # `sorted` yields in lexical path order. Only pass it where order is part
    # of the format's meaning — Supabase migrations are named
    # `<timestamp>_<name>.sql`, so lexical order is chronological and a column
    # added in one file and dropped in another only comes out right if they
    # are applied in sequence. Registration order is otherwise whatever the
    # concurrent detector walk produced, so relying on it silently would be a
    # bug.
    protected def each_spec_file(key : Noir::LocatorKey(Array(String)), sorted : Bool = false, &block : String -> Nil) : Nil
      # No `is_a?(Array(String))` guard: `CodeLocator#all` is typed to return
      # `Array(String)`, so the copies of that check in the old analyzers were
      # always true and only read as though `all` might hand back something
      # else.
      paths = CodeLocator.instance.all(key)
      paths = paths.sort if sorted

      paths.each do |path|
        # Silent, like the language engines' test-tree gates: nothing was lost.
        next if test_tree?(key, path) || generated_client_spec?(key, path)
        unless File.exists?(path)
          Noir::SkippedFiles.record(tech, path, "document disappeared after detection") if OAS_KEYS.includes?(key.name)
          next
        end

        begin
          block.call(path)
        rescue e
          logger.debug "#{self.class} failed to process #{path}"
          logger.debug_sub e
          # This walk is the one behind all 45 spec analyzers and it was the
          # only per-file rescue in the codebase that never told anyone: a
          # malformed OpenAPI document, a truncated HAR, a Postman export
          # with a bad `$ref` produced zero endpoints, no warning, and
          # `"errors": []`.
          Noir::SkippedFiles.record(tech, path, e.message.presence || e.class.name)
        end
      end
    end

    private def test_tree?(key : Noir::LocatorKey(Array(String)), path : String) : Bool
      SpecificationEngine.test_tree?(key, base_relative_path(path))
    end

    # The gate itself, on a scan-base-relative path. Public so an analyzer that
    # drains a spec key outside `each_spec_file` (`go_connect_rpc` reads the
    # gRPC protos) applies the very same rule instead of a copy of it.
    def self.test_tree?(key : Noir::LocatorKey(Array(String)), relative : String) : Bool
      return false if CLIENT_COLLECTION_KEYS.includes?(key.name)

      relative.matches?(TEST_TREE) || (SCHEMA_KEYS.includes?(key.name) && relative.matches?(SCHEMA_TEST_TREE))
    end

    # The OpenAPI document an SDK was generated *from* is copied into the SDK
    # (`api/openapi.yaml`) and describes a remote API the SDK consumes. The
    # generator records it in `.openapi-generator/FILES` beside the client
    # runtime; a server stub's manifest lists the document too, so the client
    # runtime must be there and no server-side file or server generator may
    # be. The climb stops at the scan base: `-b sdk/api` was asked for.
    private def generated_client_spec?(key : Noir::LocatorKey(Array(String)), path : String) : Bool
      return false unless OAS_KEYS.includes?(key.name)

      base = configured_base_for(path)
      return false if base.empty?

      dir = File.dirname(path)
      while Noir::PathScope.under_root?(dir, base)
        manifest = File.join(dir, ".openapi-generator", "FILES")
        if File.file?(manifest) && (content = CodeLocator.instance.read_source(manifest))
          lines = content.lines.map(&.strip)
          return lines.includes?(path[(dir.size + 1)..]) &&
            lines.any?(&.matches?(GENERATED_CLIENT_FILE)) &&
            lines.none?(&.matches?(GENERATED_SERVER_FILE)) &&
            !server_generator_configured?(dir)
        end

        parent = File.dirname(dir)
        break if parent == dir
        dir = parent
      end
      false
    rescue
      false
    end

    # A server generator named in the `openapitools.json` beside the manifest.
    # Any one of several is enough: keeping a document is the safe direction.
    private def server_generator_configured?(dir : String) : Bool
      config = File.join(dir, "openapitools.json")
      content = CodeLocator.instance.read_source(config)
      content ? content.scan(GENERATOR_NAME).any?(&.[1].matches?(SERVER_GENERATOR)) : false
    rescue File::NotFoundError
      false
    end

    # `each_spec_file` plus the `Details` almost every caller builds from
    # the path as its first statement.
    protected def each_spec_file_with_details(key : Noir::LocatorKey(Array(String)), &block : String, Details -> Nil) : Nil
      each_spec_file(key) do |path|
        block.call(path, Details.new(PathInfo.new(path)))
      end
    end

    # `Details` for one operation of a specification document: the same
    # document `details` names, plus the line the operation is declared on.
    #
    # Falls back to `details` untouched when the index has no line for the
    # key path — an operation reached through a `$ref` is declared in the
    # file the ref points at, not at `paths/<path>/<method>` of this one, and
    # a wrong line a reviewer would trust is worse than no line at all.
    #
    # A fresh `Details` per operation also stops every endpoint of a document
    # sharing one `code_paths` array by reference.
    protected def operation_details(details : Details,
                                    index : Noir::SpecLineIndex,
                                    keys : Array(String)) : Details
      path_info = details.code_paths.first?
      return details unless path_info
      line = index.line(keys)
      return details unless line
      Details.new(PathInfo.new(path_info.path, line))
    end

    # The path of a request URL as written in a `.http` or Insomnia file —
    # absolute, host-prefixed (`localhost:3000/users`) or path-only — with
    # each `template_var` placeholder left unresolved turned into a `:name`
    # path parameter. Returns "" for a non-HTTP scheme.
    protected def template_url_path(url_string : String, template_var : Regex) : String
      stripped = url_string.strip
      return "" if stripped.empty?

      if stripped =~ /^https?:\/\//i
        if uri = parse_absolute_url(stripped)
          path = uri.path
          return template_path(path.empty? ? "/" : path, template_var)
        end
        # `http://localhost:{{port}}/x` is no URI (the port is not numeric),
        # but its templated authority is still a host: read it host-prefixed.
        stripped = stripped.split("://", 2)[1]
        return "" unless stripped.split(/[\/?#]/, 2)[0].matches?(template_var)
      elsif stripped =~ /^[A-Za-z][A-Za-z0-9+.-]*:\/\//
        return ""
      end

      # No scheme — treat as path-only or host-prefixed.
      without_query = stripped.split("?", 2)[0].split("#", 2)[0]
      path = without_query
      unless path.starts_with?("/")
        if looks_host_prefixed?(path)
          parts = path.split("/", 2)
          return "/" if parts.size == 1
          path = "/" + parts[1]
        else
          path = "/" + path
        end
      end
      template_path(path, template_var)
    end

    # A `{{ var }}` placeholder, the template syntax of `.http`, Hurl and
    # Thunder Client files (Hoppscotch's `<<var>>` is rewritten to it).
    MUSTACHE_VAR = /\{\{\s*([A-Za-z0-9_.-]+)\s*\}\}/

    # Name *and* value of each query pair in a request URL, as written in an
    # API-client file (`.http`, Hurl, Hoppscotch, Thunder Client). Such a
    # file records a concrete request, so the value is real data — except a
    # value still carrying `{{...}}`, which is a placeholder the caller's
    # environment never resolved and is left empty.
    protected def request_query_pairs(url_string : String) : Array(Tuple(String, String))
      # The first `#` ends the request URL even when the authority contains
      # an unresolved template and cannot be parsed as a URI.
      query = url_string.partition('#')[0].partition('?')[2]

      pairs = [] of Tuple(String, String)
      query.split('&').each do |pair|
        next if pair.empty?
        name, _, raw_value = pair.partition('=')
        name = name.strip
        next if name.empty?
        name = decode_form_value(name)
        value = raw_value.strip
        value = "" if value.includes?("{{")
        value = decode_form_value(value)
        pairs << {name, value}
      end
      pairs
    end

    protected def decode_form_value(value : String) : String
      decoded = URI.decode_www_form(value)
      decoded.valid_encoding? ? decoded : value
    end

    # Top-level keys (and stringified values) of a JSON object request body.
    # API clients allow an unquoted placeholder as a JSON value (`"n":
    # {{count}}`, `{{$randomInt 5 200}}`), which is invalid JSON, so a failed
    # parse is retried with every `placeholder` or `{{...}}` in value position
    # nulled out. Match complete JSON strings first so recovery leaves their
    # contents intact, including placeholder-like text after a colon.
    protected def json_body_pairs(text : String, placeholder : Regex) : Array(Tuple(String, String))
      stripped = text.strip
      return [] of Tuple(String, String) unless stripped.starts_with?('{')
      parsed = json_any?(stripped) || begin
        recovered = stripped.gsub(/"(?:[^"\\]|\\.)*"|([:\[,]\s*)(?:#{placeholder}|\{\{[^{}]*\}\})/m) do |match, data|
          prefix = data[1]?
          prefix ? "#{prefix}null" : match
        end
        json_any?(recovered)
      end
      hash = parsed.try(&.as_h?)
      return [] of Tuple(String, String) unless hash
      hash.map { |k, v| {k, json_value_text(v)} }
    end

    # A JSON value as request text: nested objects and arrays as JSON, not
    # `JSON::Any#to_s`'s Crystal inspect form.
    protected def json_value_text(value : JSON::Any) : String
      value.raw.is_a?(Hash) || value.raw.is_a?(Array) ? value.to_json : value.to_s
    end

    # `:name` and `{name}` placeholders in a request path.
    protected def request_path_vars(path : String) : Array(String)
      vars = [] of String
      path.scan(/:([A-Za-z_][A-Za-z0-9_]*)/) { |m| vars << m[1] }
      path.scan(/\{([A-Za-z_][A-Za-z0-9_]*)\}/) { |m| vars << m[1] }
      vars
    end

    # Headers an API-client request carries that are transport detail, not
    # attack surface.
    protected def skipped_request_header?(name : String) : Bool
      normalized = name.strip.downcase
      normalized.empty? || normalized == "content-type" || normalized == "content-length" || normalized == "host"
    end

    private def looks_host_prefixed?(value : String) : Bool
      first = value.split("/", 2).first
      first.includes?(".") || first.includes?(":") || first.downcase == "localhost" || first.includes?("{{")
    end

    private def template_path(path : String, template_var : Regex) : String
      normalized = path.empty? ? "/" : path
      normalized = "/" + normalized unless normalized.starts_with?("/")
      normalized.gsub(template_var) do
        ":#{template_var_name($1)}"
      end
    end

    private def template_var_name(name : String) : String
      normalized = name.gsub(/[^A-Za-z0-9_]/, "_")
      normalized = normalized.lstrip('_').rstrip('_')
      normalized.empty? ? "param" : normalized
    end

    # Same-document `$ref` resolution, for the analyzers that have only a
    # document root to resolve against.
    #
    # A ref that names a file is not resolved here: the caller has to say
    # *which* file wrote the ref before a relative path means anything, and
    # that is the `SpecDoc` overload below.
    protected def resolve_ref_json(root : JSON::Any, ref : String) : JSON::Any?
      return unless ref.starts_with?('#')
      pointer = URI.decode(ref[1..])
      resolve_pointer_json(root, pointer) if pointer.starts_with?('/')
    end

    # `resolve_ref_json` for the YAML parse of the same formats. Kept
    # separate rather than generic because the two `Any` types are
    # unrelated and their hashes are keyed differently — YAML mappings are
    # keyed by `YAML::Any`, not by `String`.
    protected def resolve_ref_yaml(root : YAML::Any, ref : String) : YAML::Any?
      return unless ref.starts_with?('#')
      pointer = URI.decode(ref[1..])
      resolve_pointer_yaml(root, pointer) if pointer.starts_with?('/')
    end

    # Walks a JSON Pointer (RFC 6901) from a document root — OAS2's
    # `/definitions/Name`, OAS3's `/components/schemas/Name`, AsyncAPI's
    # `/components/messages/Name`.
    #
    # `~1` and `~0` are unescaped in that order — `~0` must be decoded last
    # or a literal `~1` in a key would be corrupted by the `~` produced from
    # `~0`.
    #
    # An empty pointer is the whole document, which is what a bare
    # `./paths/pets.yaml` ref resolves to. Returns nil at the first segment
    # that does not address an object member or array element, so callers treat a
    # dangling ref as "no schema" instead of raising mid-walk.
    protected def resolve_pointer_json(root : JSON::Any, pointer : String) : JSON::Any?
      return root if pointer.empty?
      return unless pointer.starts_with?('/') && pointer.valid_encoding?
      node = root
      pointer[1..].split('/').each do |segment|
        decoded = segment.gsub("~1", "/").gsub("~0", "~")
        next_node = if hash = node.as_h?
                      hash[decoded]?
                    elsif (array = node.as_a?) && (index = pointer_array_index(decoded))
                      array[index]?
                    end
        return unless next_node
        node = next_node
      end
      node
    end

    protected def resolve_pointer_yaml(root : YAML::Any, pointer : String) : YAML::Any?
      return root if pointer.empty?
      return unless pointer.starts_with?('/') && pointer.valid_encoding?
      node = root
      pointer[1..].split('/').each do |segment|
        decoded = segment.gsub("~1", "/").gsub("~0", "~")
        next_node = if hash = node.as_h?
                      hash[YAML::Any.new(decoded)]?
                    elsif (array = node.as_a?) && (index = pointer_array_index(decoded))
                      array[index]?
                    end
        return unless next_node
        node = next_node
      end
      node
    end

    # RFC 6901 array indexes use unsigned decimal with no leading zeroes.
    private def pointer_array_index(segment : String) : Int32?
      segment.to_i? if segment.matches?(/\A(?:0|[1-9][0-9]*)\z/)
    end

    # Follows a `$ref` written in `doc`, across a local file boundary when it
    # names one. Three forms occur and all three land here:
    #
    #     $ref: '#/components/schemas/Pet'                   same document
    #     $ref: './paths/activity/activities.yaml'           another file, whole
    #     $ref: '../../openapi.yaml#/components/parameters/Fields'
    #
    # Splitting a large specification across files is the maintained shape
    # every OpenAPI toolchain recommends, and the third form is how the parts
    # reach back into the shared components — Directus's 70 path files write
    # it 640 times between them. Declining the fragment would read the
    # operations but lose every parameter they declare.
    #
    # Returns the node *together with the document it lives in*, because a
    # ref nested inside that node resolves against the file it was read from,
    # not against the caller's.
    protected def resolve_ref_json(doc : SpecDoc(JSON::Any), ref : String) : Tuple(JSON::Any, SpecDoc(JSON::Any))?
      file, pointer = split_ref(ref)

      target = file.empty? ? doc : external_json_doc(doc.path, file)
      return unless target
      if node = resolve_pointer_json(target.root, pointer)
        {node, target}
      else
        record_ref_gap(doc.path, ref, "fragment not resolved")
      end
    end

    protected def resolve_ref_yaml(doc : SpecDoc(YAML::Any), ref : String) : Tuple(YAML::Any, SpecDoc(YAML::Any))?
      file, pointer = split_ref(ref)

      target = file.empty? ? doc : external_yaml_doc(doc.path, file)
      return unless target
      if node = resolve_pointer_yaml(target.root, pointer)
        {node, target}
      else
        record_ref_gap(doc.path, ref, "fragment not resolved")
      end
    end

    # Splits and URI-decodes a `$ref`'s file part and JSON Pointer fragment;
    # either may be empty. Decode after splitting so an encoded `#` remains
    # part of the filename.
    protected def split_ref(ref : String) : Tuple(String, String)
      if index = ref.index('#')
        {URI.decode(ref[0, index]), URI.decode(ref[(index + 1)..])}
      else
        {URI.decode(ref), ""}
      end
    end

    # Cycle-breaking identity for a ref. The ref string on its own stopped
    # being one the moment refs could cross files: `./common.yaml` names a
    # different file in every directory, and `#/components/schemas/Pet` a
    # different node in every document. Two files that ref each other
    # therefore terminate on the second visit rather than recursing until the
    # stack runs out.
    protected def ref_key(doc : SpecDoc, ref : String) : String
      "#{doc.path}\u0000#{ref}"
    end

    private def external_json_doc(from_path : String, file_ref : String) : SpecDoc(JSON::Any)?
      return unless path = external_ref_path(from_path, file_ref)
      return @external_json_docs[path] if @external_json_docs.has_key?(path)

      # A JSON document's refs are parsed as JSON, even when they name a
      # `.yaml` file: grafting a `YAML::Any` subtree onto a `JSON::Any`
      # document is not something the two unrelated `Any` types allow, so a
      # cross-format target is reported unresolved rather than silently
      # dropped. The YAML side needs no such rule — YAML is a superset of
      # JSON, so a YAML document may ref a `.json` file and get it parsed.
      @external_json_docs[path] = begin
        if content = read_ref_file(from_path, path, file_ref)
          SpecDoc.new(parse_json_lenient(content), path)
        end
      rescue e
        record_ref_gap(from_path, file_ref, e.message.presence || e.class.name)
      end
    end

    # YAML 1.1 boolean spellings that Crystal's core schema resolves to Bool,
    # as a mapping key or a `name:` value. OpenAPI is YAML 1.2, where
    # `on`/`off`/`yes`/`no` are strings, so they are quoted before parsing.
    YAML11_BOOL_KEY  = /^([ \t]*(?:-[ \t]+)*)(yes|Yes|YES|no|No|NO|on|On|ON|off|Off|OFF)([ \t]*:(?:[ \t\r]|$))/m
    YAML11_BOOL_NAME = /^([ \t]*(?:-[ \t]+)*name[ \t]*:[ \t]+)(yes|Yes|YES|no|No|NO|on|On|ON|off|Off|OFF)([ \t\r]*(?:#[^\n]*)?)$/m

    protected def parse_spec_yaml(content : String) : YAML::Any
      SpecificationEngine.parse_spec_yaml(content)
    end

    def self.parse_spec_yaml(content : String) : YAML::Any
      parse_yaml(content.gsub(YAML11_BOOL_KEY, %(\\1"\\2"\\3)).gsub(YAML11_BOOL_NAME, %(\\1"\\2"\\3)))
    end

    private def external_yaml_doc(from_path : String, file_ref : String) : SpecDoc(YAML::Any)?
      return unless path = external_ref_path(from_path, file_ref)
      return @external_yaml_docs[path] if @external_yaml_docs.has_key?(path)

      @external_yaml_docs[path] = begin
        if content = read_ref_file(from_path, path, file_ref)
          SpecDoc.new(parse_spec_yaml(content), path)
        end
      rescue e
        record_ref_gap(from_path, file_ref, e.message.presence || e.class.name)
      end
    end

    # The local file a `$ref` names, or nil when it names one this scan will
    # not read. `base_dir` is the directory `file_ref` is relative to, for a
    # format (RAML `!include`) whose nested includes resolve against the
    # including fragment rather than the document being reported.
    private def external_ref_path(from_path : String, file_ref : String,
                                  base_dir : String = File.dirname(File.expand_path(from_path))) : String?
      if file_ref.matches?(REMOTE_REF)
        # noir makes no network requests during a scan. A document that hangs
        # its operations off an `https://` ref is reported as unread rather
        # than fetched behind the user's back.
        return record_ref_gap(from_path, file_ref, "remote target is not fetched")
      end

      # `p%00.yaml` decodes to a NUL byte, which the file APIs below raise
      # on — outside the per-ref rescue, so it took the rest of the document.
      if file_ref.includes?('\0')
        return record_ref_gap(from_path, file_ref.gsub('\0', "%00"), "target contains a NUL byte")
      end

      target = File.expand_path(file_ref, base_dir)

      # Containment rule: a ref target must resolve inside one of the scan
      # bases the user passed, and must not be a path they excluded. A
      # specification document is untrusted input — `../../../../etc/passwd`
      # is a well-formed ref — and a scan has no business reading, still less
      # reporting, a file outside the tree it was pointed at. The comparison
      # runs on expanded paths, so no arrangement of `..` segments or
      # trailing separators walks around it.
      #
      # `..` *within* the tree stays legal, and has to: every one of
      # Directus's path files reaches back to `../../openapi.yaml`, so a
      # blanket "no parent segments" rule would decline the very layout this
      # exists to read.
      #
      # Expansion is textual. `read_ref_file` also checks the resolved path
      # before reading, including links in intermediate directories.
      unless within_scan_base?(target)
        return record_ref_gap(from_path, file_ref, "target is outside the scan base")
      end

      if excluded_path?(target)
        return record_ref_gap(from_path, file_ref, "target is excluded by --exclude-path")
      end

      target
    end

    # Reads a ref target, or records why it could not be read.
    private def read_ref_file(from_path : String, target : String, file_ref : String) : String?
      # A symlinked final entry is skipped like the detector walk. On Windows,
      # follow_symlinks: false still follows an intermediate junction, so the
      # resolved target needs a separate containment check below.
      info = File.info?(target, follow_symlinks: false)
      return record_ref_gap(from_path, file_ref, "target not found") unless info
      unless info.file?
        reason = info.type.symlink? ? "target is a symbolic link (not followed)" : "target is not a regular file (#{info.type})"
        return record_ref_gap(from_path, file_ref, reason)
      end

      unless @base_paths.empty?
        resolved_target = File.realpath(target) rescue nil
        real_bases = @real_ref_bases ||= @base_paths.compact_map { |base| Noir::PathScope.normalize_root(File.realpath(base)) rescue nil }
        unless resolved_target && real_bases.any? { |base| Noir::PathScope.under_resolved_root?(resolved_target, base) }
          return record_ref_gap(from_path, file_ref, "target resolves outside the scan base")
        end
      end

      # The size and binary budget the detector walk applies to a document it
      # finds itself. A ref is a second way into the file tree, not a way
      # around that budget.
      if reason = MediaFilter.skip_check(target, info: info, sniff_binary: false)
        return record_ref_gap(from_path, file_ref, reason)
      end

      locator = CodeLocator.instance
      if locator.scan_files_active? && !locator.source_path?(target)
        return record_ref_gap(from_path, file_ref, "target is not in the scan file set")
      end

      locator.read_source(target) || record_ref_gap(from_path, file_ref, "target is not text")
    end

    # Reports a ref that was declined or could not be read, once per distinct
    # ref. A split document repeats the same ref in operation after operation,
    # so recording per occurrence would tally one broken target hundreds of
    # times.
    #
    # What gets recorded is the referring document, not the resolved target:
    # the document is a path inside the scan, reported the way the scan
    # reports every other path, while the resolved target is expanded and
    # would put the scanning machine's directory layout into a report that may
    # be shared. The ref goes into the message exactly as the document wrote
    # it, which is also the string a reader has to go and fix.
    #
    # It lands in `errors` — and in `--strict`'s exit code — like every other
    # coverage gap, because the operations behind an unread ref are endpoints
    # the scan did not find, and a silently shorter list is exactly what
    # `SkippedFiles` exists to prevent.
    private def record_ref_gap(from_path : String, file_ref : String, reason : String) : Nil
      message = "unresolved $ref '#{file_ref}': #{reason}"
      return unless @reported_refs.add?("#{from_path}\u0000#{message}")
      logger.debug { ControlChars.escape("#{from_path}: #{message}") }
      Noir::SkippedFiles.record(tech, from_path, message, noun: "referenced file")
    end

    # OAS2/OAS3: one path item or operation that raised and was skipped. The
    # rest of the document is still read, but the loss belongs in `errors` —
    # and `--strict` — like any other skipped document.
    protected def record_skipped_entry(doc_path : String, entry : String, e : Exception) : Nil
      logger.debug { ControlChars.escape("#{doc_path}: skipped #{entry}") }
      logger.debug_sub ControlChars.escape(e.to_s)
      Noir::SkippedFiles.record(tech, doc_path, "#{entry}: #{e.message.presence || e.class.name}", noun: "spec entry")
    end

    # OAS2/OAS3: adds params for the effective security requirement. Per the
    # OAS spec an operation-level `security` (including an empty `[]` that
    # opts out) wins over the global default; otherwise the global default
    # applies. `effective` is a `JSON::Any?` or a `YAML::Any?`.
    protected def apply_security(effective, schemes : Hash(String, Param), params : Array(Param))
      return if schemes.empty?
      return unless effective
      return unless requirements = effective.as_a?
      requirements.each do |requirement|
        next unless requirement_h = requirement.as_h?
        requirement_h.each_key do |scheme_name|
          if param = schemes[scheme_name.to_s]?
            params << param unless params.includes?(param)
          end
        end
      end
    end

    # The guard a declaration states for its own route; see
    # `Tag.declared_access_tagger` for why the tagger names the technology.
    protected def declared_access_tag(description : String, path : String? = nil, line : Int32? = nil,
                                      requires : Array(Access::Clause)? = nil) : Tag
      Tag.new("auth", description, Tag.declared_access_tagger(tech), path, line, requires)
    end

    # OAS2/OAS3: what the effective `security` says about anonymous callers.
    # The requirements are alternatives and each one's schemes are all
    # needed, so the operation refuses anonymous callers only when every
    # alternative names a scheme. `[]` and an empty `{}` alternative (the
    # spelling for optional auth) admit them. No `security` at all says
    # nothing, so it adds no tag.
    #
    # An alternative naming a scheme the document does not define
    # (`defined_schemes`, nil when it defines none) cannot be checked by
    # anyone, so it is not evidence of a guard. `inherited`: the operation
    # took the root `security` rather than stating its own, which the
    # description says, since generators set that default for every route.
    protected def security_access_tag(effective, inherited : Bool, defined_schemes : Hash(String, String?)?) : Tag?
      return unless nodes = effective.try(&.as_a?)

      requirements = nodes.map { |node| OasSecurityAccess.requirement(node) }
      alternatives = requirements.compact_map { |requirement| requirement.keys if requirement.is_a?(Hash) }
      if defined_schemes
        alternatives.select!(&.all? { |scheme| defined_schemes.has_key?(scheme) })
      end
      return if alternatives.empty? && !requirements.empty?
      if alternatives.empty? || alternatives.any?(&.empty?)
        description = "OAS security admits anonymous callers"
        return Tag.new("anonymous", description, Tag.declared_access_tagger(tech),
          requires: [Access::Clause.new([Access::Atom.new(:anonymous)], description)])
      end

      origin = " (inherited from the spec's root security)" if inherited
      description = "Protected by OAS security #{alternatives.map(&.join(" + ")).join(" or ")}#{origin}"
      # The description names the alternatives a server can check; the
      # requirement keeps the others as unread alternatives.
      declared_access_tag(description, requires: Access.clauses(OasSecurityAccess.cnf(requirements, defined_schemes, description), description))
    end

    # OAS2/OAS3: each scheme a `securitySchemes` / `securityDefinitions`
    # mapping defines, with its `type`, or nil when the document has none.
    protected def defined_security_schemes(registry) : Hash(String, String?)?
      registry.try(&.as_h?).try &.to_h { |name, scheme| {name.to_s, scheme.as_h?.try(&.["type"]?).try(&.as_s?)} }
    end

    # OAS2/OAS3: whether the operation states its own `security`.
    protected def declares_security?(operation : JSON::Any) : Bool
      operation.as_h?.try(&.has_key?("security")) || false
    end

    protected def declares_security?(operation : YAML::Any) : Bool
      operation.as_h?.try(&.has_key?(YAML::Any.new("security"))) || false
    end

    # OAS2/OAS3: records one operation, with what its effective `security`
    # says about anonymous callers.
    protected def push_operation(url : String, method : String, params : Array(Param), details : Details,
                                 effective_security, inherited : Bool, defined_schemes : Hash(String, String?)?) : Nil
      endpoint = params.empty? ? Endpoint.new(url, method, details) : Endpoint.new(url, method, params, details)
      security_access_tag(effective_security, inherited, defined_schemes).try { |tag| endpoint.add_tag(tag) }
      @result << endpoint
    end

    # OAS2/OAS3: resolves the `$ref` a Path Item may stand in for, and
    # reports which document the result came from: with the operations in
    # `./paths/activity/activities.yaml`, every ref inside them resolves from
    # that file, not from the entry document that named it.
    #
    # Operations go through it too: OAS allows `$ref` only on a Path Item,
    # but split specs write `get: {$ref: ./ops/list.yaml}` and JSON
    # Reference resolvers inline it.
    protected def resolve_path_item_json(doc : SpecDoc(JSON::Any), path_obj : JSON::Any, seen : Set(String) = Set(String).new) : Tuple(JSON::Any, SpecDoc(JSON::Any))
      return {path_obj, doc} unless path_obj_h = path_obj.as_h?
      return {path_obj, doc} unless ref = path_obj_h["$ref"]?.try(&.as_s?)
      unless seen.add?(ref_key(doc, ref))
        record_ref_gap(doc.path, ref, "cyclic path item or operation reference")
        return {path_obj, doc}
      end
      if resolved = resolve_ref_json(doc, ref)
        node, ref_doc = resolved
        record_ref_gap(doc.path, ref, "path item or operation target is not a mapping") unless node.as_h?
        resolve_path_item_json(ref_doc, node, seen)
      else
        {path_obj, doc}
      end
    end

    protected def resolve_path_item_yaml(doc : SpecDoc(YAML::Any), path_obj : YAML::Any, seen : Set(String) = Set(String).new) : Tuple(YAML::Any, SpecDoc(YAML::Any))
      return {path_obj, doc} unless path_obj_h = path_obj.as_h?
      return {path_obj, doc} unless ref_node = path_obj_h[YAML::Any.new("$ref")]?
      return {path_obj, doc} unless ref = ref_node.as_s?
      unless seen.add?(ref_key(doc, ref))
        record_ref_gap(doc.path, ref, "cyclic path item or operation reference")
        return {path_obj, doc}
      end
      if resolved = resolve_ref_yaml(doc, ref)
        node, ref_doc = resolved
        record_ref_gap(doc.path, ref, "path item or operation target is not a mapping") unless node.as_h?
        resolve_path_item_yaml(ref_doc, node, seen)
      else
        {path_obj, doc}
      end
    end

    # The non-empty strings of a YAML sequence (k8s `hosts` / `hostnames`).
    protected def string_list(node : YAML::Any?) : Array(String)
      return [] of String unless arr = node.try(&.as_a?)
      arr.compact_map(&.as_s?).reject(&.empty?)
    end

    # Required-property lists are queried for every property in a schema.
    # Convert them once to keep membership checks constant-time.
    protected def string_set(node : JSON::Any?) : Set(String)
      values = Set(String).new
      if entries = node.try(&.as_a?)
        entries.each do |entry|
          if value = entry.as_s?
            values << value
          end
        end
      end
      values
    end

    protected def string_set(node : YAML::Any?) : Set(String)
      values = Set(String).new
      if entries = node.try(&.as_a?)
        entries.each do |entry|
          if value = entry.as_s?
            values << value
          end
        end
      end
      values
    end

    # Lines of every match of `re`, by capture-1 value, in document order, in
    # one pass. `JSON::Any` keeps no positions, so array-shaped configs (Ocelot
    # `Routes[]`, KrakenD `endpoints[]`) find a route's line by its own value;
    # `take_line` hands out repeats of one value in order.
    protected def value_lines(content : String, re : Regex) : Hash(String, Array(Int32))
      lines = {} of String => Array(Int32)
      bytes = content.to_slice
      line = 1
      pos = 0
      content.scan(re) do |m|
        start = m.byte_begin(0)
        line += bytes[pos, start - pos].count('\n'.ord.to_u8)
        pos = start
        (lines[m[1]] ||= [] of Int32) << line
      end
      lines
    end

    # The next line recorded for `value`; the last one repeats once the
    # entries run out.
    protected def take_line(lines : Hash(String, Array(Int32)), value : String) : Int32?
      return unless list = lines[value]?
      list.size > 1 ? list.shift : list.first?
    end

    # `details` pointed at `line`, or `details` itself when there is none.
    protected def details_at(details : Details, line : Int32?) : Details
      return details unless line && (path_info = details.code_paths.first?)
      Details.new(PathInfo.new(path_info.path, line))
    end

    # The non-empty strings of a JSON value that may be one string or an
    # array of them (gateway configs write `"Methods": "GET"` and
    # `"Methods": ["GET"]` interchangeably).
    protected def json_strings(node : JSON::Any?) : Array(String)
      return [] of String unless node
      if value = node.as_s?
        value.empty? ? [] of String : [value]
      else
        node.as_a?.try(&.compact_map(&.as_s?.presence)) || [] of String
      end
    end

    # First element child of `node` named `name` (XML formats: Burp, OData
    # EDMX, WSDL).
    protected def find_child(node : XML::Node, name : String) : XML::Node?
      node.children.find { |c| c.element? && c.name == name }
    end

    protected def each_child(node : XML::Node, name : String, &)
      node.children.each do |c|
        yield c if c.element? && c.name == name
      end
    end

    # Dedups on (name, param_type), mirroring `Endpoint#push_param`.
    # Used while a param array is still being assembled, before the
    # `Endpoint` exists.
    protected def push_param_once(params : Array(Param), param : Param) : Nil
      return if param.name.empty?
      identity = parameter_identity(param.name, param.param_type)
      return if params.any? { |existing| parameter_identity(existing.name, existing.param_type) == identity }
      params << param
    end

    # HTTP header field names are case-insensitive, unlike query, cookie and
    # body property names. Use the same identity for extraction and OAS
    # parameter overrides while preserving the first spelling for output.
    protected def parameter_identity(name : String, param_type : String) : Tuple(String, String)
      {param_type == "header" ? name.downcase : name, param_type}
    end

    # Appends a valueless `Param` unless an equal one is already present.
    #
    # Schema walks reach the same property twice whenever a document
    # composes schemas (`allOf`, a `$ref` pulled in from two places), so the
    # dedupe is load-bearing, not defensive. Equality is full `Param`
    # equality; the value is always `""` here, so it reduces to name +
    # param_type.
    protected def add_param(params : Array(Param), name : String, param_type : String, *, schema : ParamSchema? = nil, required : Bool? = nil)
      return if name.empty?
      param = Param.new(name, "", param_type)
      param.schema = schema
      param.required = required
      identity = parameter_identity(name, param_type)
      if index = params.index { |existing| parameter_identity(existing.name, existing.param_type) == identity }
        existing = params[index]
        existing.schema ||= schema
        existing.required = required if existing.required.nil?
        params[index] = existing
      else
        params << param
      end
    end

    protected def request_schema(doc : SpecDoc(T), schema : T, location : String, depth : Int32 = 0) : ParamSchema? forall T
      return if depth > 8 || schema.as_h?.nil?
      if ref = schema["$ref"]?.try(&.as_s?)
        return request_schema_ref(doc, ref, location, depth)
      end
      properties = schema["properties"]?.try(&.as_h?)
      type = schema["type"]?.try(&.as_s?) || ("object" if properties)
      return unless type && type.in?("object", "array", "boolean", "integer", "number", "string", "null")
      typed_request_schema(doc, schema, location, depth, type)
    end

    protected def typed_request_schema(doc : SpecDoc(T), schema : T, location : String, depth : Int32, type : String) : ParamSchema forall T
      properties = schema["properties"]?.try(&.as_h?)
      items = schema["items"]?.try { |item| request_schema(doc, item, location, depth + 1) }
      values = schema["enum"]?.try(&.as_a?).try &.compact_map do |value|
        raw = value.raw
        raw if raw.is_a?(ParamSchema::Scalar)
      end
      children = properties.try do |props|
        required = string_set(schema["required"]?)
        params = [] of Param
        props.each do |name, property|
          next if read_only_property?(property)
          add_param(params, name.to_s, location, schema: request_schema(doc, property, location, depth + 1), required: required.includes?(name.to_s))
        end
        params
      end
      ParamSchema.new(type, enum_values: values, properties: children, items: items)
    end

    protected def request_schema_cache_key(doc : SpecDoc, ref : String, location : String, depth : Int32) : String
      "#{File.expand_path(doc.path)}\u0000#{ref}\u0000#{location}\u0000#{depth}"
    end

    # Reused component schemas are common across operations. Memoize only
    # `$ref` roots, leaving inline schemas cheap and avoiding repeated tree
    # construction for shared request models.
    private def request_schema_ref(doc : SpecDoc(JSON::Any), ref : String, location : String, depth : Int32) : ParamSchema?
      key = request_schema_cache_key(doc, ref, location, depth)
      return @request_schema_json_cache[key] if @request_schema_json_cache.has_key?(key)
      resolved = resolve_request_schema(doc, ref)
      @request_schema_json_cache[key] = resolved ? request_schema(resolved[1], resolved[0], location, depth + 1) : nil
    end

    private def request_schema_ref(doc : SpecDoc(YAML::Any), ref : String, location : String, depth : Int32) : ParamSchema?
      key = request_schema_cache_key(doc, ref, location, depth)
      return @request_schema_yaml_cache[key] if @request_schema_yaml_cache.has_key?(key)
      resolved = resolve_request_schema(doc, ref)
      @request_schema_yaml_cache[key] = resolved ? request_schema(resolved[1], resolved[0], location, depth + 1) : nil
    end

    private def resolve_request_schema(doc : SpecDoc(JSON::Any), ref : String)
      resolve_ref_json(doc, ref)
    end

    private def resolve_request_schema(doc : SpecDoc(YAML::Any), ref : String)
      resolve_ref_yaml(doc, ref)
    end

    # True when a schema property is marked `readOnly: true`. OAS 2 and 3
    # both define such a property as response-only, so it is not part of
    # the request input surface. Only a literal boolean `true` counts:
    # `readOnly: false`, a missing key, a non-boolean value and `writeOnly`
    # all leave the property in. The node itself is never modified.
    protected def read_only_property?(prop : JSON::Any) : Bool
      return false unless h = prop.as_h?
      h["readOnly"]?.try(&.as_bool?) == true
    end

    protected def read_only_property?(prop : YAML::Any) : Bool
      return false unless h = prop.as_h?
      h[YAML::Any.new("readOnly")]?.try(&.as_bool?) == true
    end
  end
end
