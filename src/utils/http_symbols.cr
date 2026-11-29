# The verbs a framework's own `any`/`all`/`*` route helper registers.
ANY_ROUTE_HTTP_METHODS = ["GET", "POST", "PUT", "PATCH", "DELETE", "OPTIONS", "HEAD"]

# The concrete verbs a wildcard route (`ANY`/`ALL`/`*`) fans out to.
#
# `QUERY` (RFC 10008) is deliberately absent: fanning every wildcard route
# out to a QUERY endpoint would add one endpoint per catch-all route in
# every framework — reported, probed, and exported — for a verb almost no
# deployed app intends to serve. A `QUERY` endpoint is emitted only where
# a route declares the verb explicitly.
WILDCARD_HTTP_METHODS = ANY_ROUTE_HTTP_METHODS + ["TRACE"]
SYNTHETIC_ANY_METHODS = ["ANY", "ALL", "*"]

def get_symbol(method : String)
  symbol = {
    "GET"     => :get,
    "POST"    => :post,
    "PUT"     => :put,
    "DELETE"  => :delete,
    "PATCH"   => :patch,
    "OPTIONS" => :options,
    "HEAD"    => :head,
    "TRACE"   => :trace,
    "CONNECT" => :connect,
    "QUERY"   => :query,
  }

  symbol[method]
end

# RFC 9110 method = token. Validate the original bytes before case folding.
HTTP_METHOD_TOKEN_RE = /\A[!#$%&'*+.^_`|~A-Za-z0-9-]+\z/

# The HTTP methods Noir recognizes by name. `QUERY` (RFC 10008) is
# accepted core-wide, but a framework analyzer adds it to its own verb
# table only when the upstream framework actually routes the verb —
# adding it speculatively would report endpoints the framework itself
# answers with 405.
ALLOWED_HTTP_METHODS = ["GET", "POST", "PUT", "DELETE", "PATCH", "OPTIONS", "HEAD", "TRACE", "CONNECT", "QUERY"]

# The verbs the read-vs-write heuristics treat as reads: GET/HEAD/OPTIONS
# plus QUERY (safe + idempotent per RFC 10008). TRACE, though RFC-safe, is
# excluded — it echoes the request rather than reading a resource, and no
# consumer ever counted it as a read. One shared set so the admin/webhook
# taggers, the ai_context unsafe-method signal, and the probe path-filler
# cannot drift on which verbs are safe. Callers normalize case themselves.
SAFE_HTTP_METHODS = Set{"GET", "HEAD", "OPTIONS", "QUERY"}

# Verbs an endpoint can carry that are not HTTP methods: the wildcard
# `ANY`, and the AsyncAPI / messaging verbs used by event-driven endpoints.
SYNTHETIC_ENDPOINT_METHODS = ["ANY", "PUBLISH", "SUBSCRIBE", "SEND", "RECEIVE"]

# The synthetic verb CLI entry points carry (`cli://<binary>/<subcommand>`).
CLI_ENDPOINT_METHOD = "CLI"

# The synthetic verb MCP entry points carry (`mcp://<server>/tools/<name>`).
# Not in `ENDPOINT_METHODS`: the probe matchers read that list to decide
# whether a bare `--probe-match` pattern names a verb or a URL substring.
# MCP endpoints are never probed, and `mcp` is a URL substring people do
# filter on (a streamable HTTP server is usually mounted at `/mcp`).
MCP_ENDPOINT_METHOD = "MCP"

# Known endpoint verbs. Consumers that have to
# tell "this token names a method" from "this token is part of a URL"
# (the probe matchers) read this instead of keeping their own list.
ENDPOINT_METHODS = ALLOWED_HTTP_METHODS + SYNTHETIC_ENDPOINT_METHODS + [CLI_ENDPOINT_METHOD]

def endpoint_method_token?(token : String) : Bool
  ENDPOINT_METHODS.includes?(token.upcase)
end

def synthetic_any_method?(method : String) : Bool
  SYNTHETIC_ANY_METHODS.includes?(method.upcase)
end

def expand_synthetic_http_methods(method : String) : Array(String)
  return [] of String unless method.matches?(HTTP_METHOD_TOKEN_RE)
  normalized = method.upcase(:ascii)
  return WILDCARD_HTTP_METHODS if synthetic_any_method?(normalized)

  [normalized]
end

def requestable_http_methods(method : String) : Array(String)
  expand_synthetic_http_methods(method).select { |candidate| ALLOWED_HTTP_METHODS.includes?(candidate) }
end
