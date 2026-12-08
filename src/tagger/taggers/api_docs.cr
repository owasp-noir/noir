require "../../models/tagger"
require "../../models/endpoint"

# Flags API documentation / schema endpoints — Swagger UI, OpenAPI/JSON
# specs, GraphiQL, ReDoc, RapiDoc, WSDL/WADL, Spring `…/api-docs`. These
# expose the full API surface (every route, parameter, and model) and
# are very frequently reachable without authentication, so they are a
# high-value recon target and an information-disclosure risk.
@[Noir::TaggerFor(key: "api_docs", name: "API Docs Tagger", desc: "Identifies API documentation/schema endpoints (Swagger, OpenAPI, GraphiQL, ReDoc, WSDL)", order: 160)]
class ApiDocsTagger < Tagger
  # Matched against slash/dot-delimited segments (hyphens and
  # underscores kept inside a segment) so `/swagger-ui.html`,
  # `/v3/api-docs`, and `/openapi.json` are all recognized while a
  # generic `/docs` documentation site is not (FastAPI apps are still
  # caught via `/openapi.json` / `/redoc`).
  DOC_SEGMENTS = Set{
    "swagger", "swagger-ui", "swagger-resources",
    "openapi", "openapi3", "redoc", "graphiql", "rapidoc",
    "wsdl", "wadl", "api-docs", "api-doc",
    "asyncapi", "api-json", "api-yaml", "apispec", "apispec_1",
    # OAuth/OIDC/SMART discovery documents — machine-readable service
    # descriptions in the same class as WSDL/OpenAPI. They enumerate the
    # auth surface (every endpoint, supported scopes/grants, jwks_uri) and
    # are almost always unauthenticated, so they are a first-stop recon
    # target. Served both at `/.well-known/<name>` and bare `/<name>`; the
    # names are specific enough to carry no benign collision.
    "openid-configuration", "oauth-authorization-server",
    "oauth-protected-resource", "smart-configuration",
  }

  # Separator-insensitive lookup so `/swagger_ui`, `/swaggerui`,
  # `/open-api`, and `/api_docs` all match regardless of whether the
  # source used `-`, `_`, or no separator at all.
  DOC_SEGMENTS_NORMALIZED = DOC_SEGMENTS.map(&.gsub(/[-_]/, "")).to_set

  # `openapi` also prefixes business routes of an "Open API" product
  # (`/v1/open-api/items`), so it marks a document only as the last path
  # segment (`/openapi`, `/openapi.json`), above a spec file
  # (`/openapi/v1.json`), or directly above a format name as the last
  # segment (`/openapi/json`). Not above a path parameter: that is an
  # "Open API" resource (`/v1/open-api/{itemId}`).
  NAMESPACE_DOC_SEGMENTS = Set{"openapi", "openapi3"}
  SPEC_EXTENSIONS        = Set{"json", "yaml", "yml"}

  private def check_endpoint(endpoint : Endpoint)
    return if static_asset_url?(endpoint.url)

    segments = doc_segments(endpoint.url)
    check = segments.any? { |seg| doc_segment?(seg.gsub(/[-_]/, ""), endpoint.url) } ||
            api_schema?(segments)

    if check
      tag = Tag.new(
        "api_docs",
        "API documentation / schema endpoint (Swagger, OpenAPI, GraphiQL, ReDoc, WSDL); exposes the full API surface and is frequently reachable without authentication — review for unauthenticated exposure and information disclosure.",
        "ApiDocs"
      )
      endpoint.add_tag(tag)
    end
  end

  private def stripped_path(url : String) : String
    path = url.split("?", 2)[0].split("#", 2)[0].downcase
    path = path.sub(/\A(?:https?|wss?):\/\/[^\/]*/, "")
    path.sub(/\A[a-z][a-z0-9+.-]*:\/\//, "")
  end

  private def doc_segments(url : String) : Array(String)
    stripped_path(url).split(/[\/.]+/, remove_empty: true)
  end

  private def doc_segment?(segment : String, url : String) : Bool
    return false unless DOC_SEGMENTS_NORMALIZED.includes?(segment)
    return true unless NAMESPACE_DOC_SEGMENTS.includes?(segment)

    path = stripped_path(url).split("/", remove_empty: true)
    last = path.last? || ""
    parts = last.split(".")
    return true if parts[0].gsub(/[-_]/, "") == segment

    path.size >= 2 && path[-2].gsub(/[-_]/, "") == segment &&
      (SPEC_EXTENSIONS.includes?(last) || (parts.size > 1 && SPEC_EXTENSIONS.includes?(parts.last)))
  end

  # `schema` is too generic to match on its own (GraphQL `/schema`,
  # resource schema routes), so only flag the drf-spectacular
  # `/api/schema/` shape: a `schema` segment directly preceded by an
  # `api`/`openapi` token or by `api`/`openapi` + a version token
  # (`/api/v1/schema`). This keeps the documentation endpoint while
  # excluding data-schema sub-resources like `/api/forms/{id}/schema` or
  # `/api/forms/v1/schema` that merely return a JSON Schema for a resource.
  private def api_schema?(segments : Array(String)) : Bool
    idx = segments.index("schema")
    return false unless idx && idx > 0

    prev = segments[idx - 1].gsub(/[-_]/, "")
    return true if prev == "api" || prev == "openapi"

    if version_segment?(prev) && idx >= 2
      before_ver = segments[idx - 2].gsub(/[-_]/, "")
      return before_ver == "api" || before_ver == "openapi"
    end

    false
  end

  # A version path token such as `v1`, `v2`, `v10`.
  private def version_segment?(segment : String) : Bool
    !!(segment =~ /\Av\d+\z/)
  end
end
