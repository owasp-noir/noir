+++
title = "Using the Tagger for Contextual Analysis"
description = "Tag endpoints and parameters to point out features and likely security risks."
weight = 3
sort_by = "weight"

+++

Taggers add tags to endpoints and parameters. A tag says what the endpoint does or where the risk may be, for example a parameter that may be open to SQL injection, or a login endpoint.

{% mascot(mood="inspect") %}
Tags are my magnifying glass. A parameter named redirect_url gets flagged as ssrf before anyone reads the handler.
{% end %}

<img src="./tagger.png" alt="Noir output where endpoints carry tags: GET /token is tagged oauth, and GET /api/me is tagged sqli." width="769" height="172" loading="lazy" decoding="async">

## Usage

Taggers are off by default. `--verbose`, `--ai-context`, `-f only-tag` and `-f access-matrix` turn them all on. To pick them yourself, use these flags:

**Enable all taggers** (`-T` / `--use-all-taggers`)

```bash
noir scan <BASE_PATH> -T
# equivalent: noir scan <BASE_PATH> --use-all-taggers
```

**Enable specific taggers** (list available ones with `noir list taggers`)

```bash
noir scan <BASE_PATH> --use-taggers hunt,oauth
```

## Custom tag rules

To tag what matters in your own codebase (internal routes, a billing module, a partner API), write a tag rule in YAML and pass it with `--tagger-rules`. The flag takes a rule file or a directory, which is searched for `*.yml` / `*.yaml`, and can be repeated. Rules loaded this way always run, so you don't need `-T` as well. They also run in addition to whatever `-T` or `--use-taggers` selects.

```yaml
# team-rules/internal.yml
key: internal_api
name: Internal API Tagger
summary: Flags routes the public gateway never exposes
order: 115
tag:
  tagger: Internal
  description: Internal-only route; must not be reachable from the public gateway.
match:
  any:
    - path_segment: [internal, ops]
    - param: { type: header, name: x-internal-token }
examples:
  match: [{ url: /internal/health }]
  no_match: [{ url: /api/internals }]
```

```bash
noir scan <BASE_PATH> --tagger-rules ./team-rules
noir list taggers --tagger-rules ./team-rules   # check the rules and their examples without scanning
```

To load the rules on every scan, set `tagger_rules_path` in the config file. If a rule file is malformed, or its `key` is already taken by another tagger, the scan stops before it starts and the error names the file. If an `examples` entry doesn't behave as stated, noir prints a warning. The [rule format](https://github.com/owasp-noir/noir/blob/main/src/tagger/rules/README.md) lists every condition. The built-in YAML rules for `login`, `payment`, `export`, and `cron` include examples that show which endpoints match. [Built-in YAML rules](https://github.com/owasp-noir/noir/tree/main/src/tagger/rules)

## Output

Tags appear in a `tags` array, both on the endpoint and on each parameter. Each tag has three fields:

| Field | Meaning |
|---|---|
| `name` | Short identifier, such as `sqli` or `oauth` |
| `description` | Human-readable explanation |
| `tagger` | The tagger that produced it, such as `Hunt` for vulnerability patterns or `Oauth` for authentication flows |

```json
{
  "url": "/token",
  "method": "GET",
  "params": [
    {
      "name": "redirect_url",
      "value": "",
      "param_type": "form",
      "tags": [
        {
          "name": "ssrf",
          "description": "This parameter may be vulnerable to Server Side Request Forgery (SSRF) attacks.",
          "tagger": "Hunt"
        }
      ]
    }
  ],
  "protocol": "http",
  "tags": [
    {
      "name": "oauth",
      "description": "Suspected OAuth endpoint for granting 3rd party access.",
      "tagger": "Oauth"
    }
  ]
}
```

Endpoint tags also go into the AI context as signals, so they show up in the per-endpoint summary an AI reviewer reads.

## Tag categories

Run `noir list taggers` for the current list.

| Category | Taggers | What they tag |
|---|---|---|
| Parameter vulnerability classes | `hunt` | Parameters whose names match known risky patterns (`sqli`, `ssrf`, `idor`, `file-inclusion`, `command-injection`, …) |
| Protocol / interface | `graphql`, `soap`, `websocket`, `mcp`, `cors`, `rpc` | Endpoints that use that protocol or interface |
| Authentication & tokens | `oauth`, `jwt` | OAuth and JWT authentication endpoints |
| Framework-aware auth | `django_auth`, `flask_auth`, `fastapi_auth`, `python_misc_auth`, `spring_auth`, `jaxrs_auth`, `quarkus_auth`, `micronaut_auth`, `java_misc_auth`, `ktor_auth`, `scala_auth`, `express_auth`, `nestjs_auth`, `hono_auth`, `nextjs_auth`, `adonisjs_auth`, `medusa_auth`, `socketio_auth`, `js_misc_auth`, `go_auth`, `rust_auth`, `ruby_auth`, `php_auth`, `aspnet_auth`, `fastendpoints_auth`, `elixir_auth`, `swift_auth`, `crystal_auth`, `perl_auth` | Endpoints that require login, with `auth`. `nestjs_auth` and `ruby_auth` also add `authz` when a role or policy check guards the route |
| Endpoint purpose | `login`, `payment`, `pii`, `webhook`, and others | See [Endpoint purpose](#endpoint-purpose) |
| Framework protections and risks | `rails_security`, `spring_security`, `rust_security`, `go_security` | Security controls, and disabled secure defaults (see below) |

`rpc` marks JSON-RPC and XML-RPC interfaces, which can dispatch several methods through one endpoint.

### Endpoint purpose

These tags say what an endpoint is for, so reviewers can start with the high-stakes ones. Each tag has the same name as its tagger.

| Tag | What it marks | What to check |
|---|---|---|
| `account_recovery` | Password reset/change, email change, MFA/OTP, and verification endpoints, where account takeover usually happens | Reset-token leaks, host-header injection in reset links, account enumeration, and missing rate limits |
| `address` | Postal and shipping addresses | Access to saved addresses and personal data exposure |
| `admin` | Admin or privileged routes (`/admin`, parameters that change privileges) | Broken access control and privilege escalation |
| `api_docs` | API documentation and schema endpoints (Swagger, OpenAPI, GraphiQL, ReDoc, WSDL) | They show the whole API and are often left without auth |
| `api_key` | API key management | Key exposure and access to other users' keys |
| `approval` | Approval and rejection workflows | Required approval steps, approver permissions, and edits after approval |
| `audit` | Audit logs and activity history | Read permissions and protection against log changes |
| `backup` | Backups, restores, and data dumps | Backup exposure and restore permissions |
| `bulk` | Batch and bulk operations | Per-item authorization, request limits, and fields open to bulk updates |
| `cache` | Cache lookup and invalidation | Access to cached data and permission to clear the cache |
| `calendar` | Calendars and event schedules | Access to event details and revocation of private calendar links |
| `captcha` | CAPTCHA generation and verification | Server-side verification and challenge reuse |
| `comment` | Comments, reviews, and replies | Content sanitization, spam controls, and edit or deletion permissions |
| `consent` | Terms and consent records | Permission to change consent and limits on granted scopes |
| `cron` | Scheduled job triggers | Scheduler authentication and safe repeated or concurrent runs |
| `crypto` | Endpoints that encrypt, decrypt, sign, hash, or manage keys | Weak algorithms, padding/signing oracles, reused IVs or salts, and key exposure |
| `debug` | Debug, diagnostic, and internal-only endpoints (debug consoles/toggles, profilers, actuator/management, pprof, heap/thread dumps, `/internal` APIs) | These should not be public. Check for information exposure and unsafe diagnostic actions |
| `device` | Device and push token registration | Account ownership and removal of obsolete tokens |
| `export` | Data export and download | Exported record permissions and CSV formula handling |
| `feed` | RSS, Atom, and activity feeds | Private content filtering and feed link revocation |
| `file` | Stored files and attachments | File ownership checks and safe path handling |
| `file_upload` | File upload endpoints | Unrestricted upload, path traversal, and malicious file handling |
| `gift` | Gift sending and claiming | Recipient checks and duplicate claims |
| `health` | Health, liveness, and readiness probes | Exposure of internal details or dependency status |
| `identity_verification` | Identity verification flows | Server-side verification with the provider and protection of identity identifiers |
| `image` | Image resizing, cropping, and thumbnails | Size limits and safe handling of image sources |
| `inventory` | Inventory, stock, and warehouses | Quantity validation, concurrent updates, and warehouse access |
| `invite` | Invitation sending and acceptance | Token expiry, intended recipient, and who can grant the role |
| `legacy` | Legacy and deprecated endpoints | Current access controls and continued need for the route |
| `llm` | LLM-backed chat, completion, and embedding endpoints | Prompt injection, context exposure, request quotas, and safe output handling |
| `location` | Location and geolocation data | Access to location history and coordinate precision |
| `login` | Sign-in, sign-up, and sign-out flows | Rate limits, account enumeration, and logout CSRF |
| `member` | Member administration and account lifecycle | Member enumeration, authorization to change member records, and handling of locked or dormant accounts |
| `messaging` | SMS and KakaoTalk message sending | Sender and recipient validation, authorization, and sending limits |
| `notification` | Push and in-app notifications | Notification ownership and permission to send to users or topics |
| `order` | Orders and shopping carts | Order ownership and enforcement of price, quantity, and state |
| `payment` | Payment and financial transaction endpoints | Amount/price tampering, currency confusion, and IDOR on financial records |
| `permission` | Roles and permissions | Authorization for role assignments and policy changes |
| `pii` | Handles personal data (SSN, card data, contact details) | Data exposure and over-collection |
| `product` | Products and catalogs | Access to unpublished items and permission to change prices or stock |
| `profile` | User profiles and current-account details | Profile ownership and fields a caller can update |
| `promotion` | Coupons, points, rewards, and gift cards | Code reuse and balance changes |
| `proxy` | Server-side proxying and URL fetching | Allowed destinations and handling of forwarded credentials |
| `reaction` | Likes, votes, follows, and bookmarks | Duplicate submissions and access to private reactions |
| `redirect` | Client redirects | Validation of redirect destinations |
| `report` | Reports, analytics, and statistics | Data access restrictions and query limits |
| `reservation` | Reservations, bookings, and appointments | Booking ownership, cancellation permissions, and concurrent requests |
| `search` | Search, lookup, and autocomplete | Access filtering, query handling, and page size limits |
| `session` | Session and token lifecycle | Token rotation and invalidation after logout |
| `settings` | User and system settings | Permissions and fields exposed for reads or updates |
| `share` | Shared links | Token strength, expiration, and access scope |
| `shipping` | Shipping, delivery, and parcel tracking | Access to shipment details and changes after payment |
| `stream` | HTTP streaming and server-sent events | Connection limits and access after credentials expire |
| `subscription` | Subscription and unsubscribe flows | Authorization to change other users' subscriptions and paid status |
| `support` | Customer support, inquiries, and tickets | Ticket ownership and handling of customer-submitted content |
| `survey` | Surveys and polls | Duplicate responses, anonymity, and access to results |
| `sync` | Data synchronization | Account or tenant isolation, replay protection, and update ordering |
| `tenant` | Teams, organizations, and workspaces | Tenant isolation and permission to manage members and roles |
| `version` | Application version and build information | Exposure of framework, dependency, or build details |
| `webhook` | Inbound webhook and callback endpoints | Signature validation, replay protection, and SSRF on outbound calls |

### Framework protections and risks

These taggers mark two things on the endpoints affected: a framework's security controls, and places where code turns off the framework's secure defaults.

**Rails** (`rails_security`)

| Tag | What it marks |
|---|---|
| `csrf-protection` | CSRF verification disabled (`skip_before_action :verify_authenticity_token`, `skip_forgery_protection`) or downgraded (`protect_from_forgery with: :null_session`). Rails protects state-changing requests by default, so check every explicit opt-out |
| `mass-assignment` | Strong Parameters bypassed (`params.permit!`, `params.to_unsafe_h`, or a raw `params[:x]` hash passed to a model writer such as `Model.new(params[:user])`). Check for attacker-controlled writes to fields like privilege flags or owner columns |
| `rate-limit` | Actions throttled by the Rails 8 native `rate_limit` macro. Its absence on login or recovery routes is itself a finding |

**Spring** (`spring_security`). It complements the `spring_auth` authentication tagger.

| Tag | What it marks |
|---|---|
| `csrf-protection` | CSRF turned off in a `SecurityFilterChain`, either wholesale (`csrf().disable()`, `csrf(AbstractHttpConfigurer::disable)`, Kotlin `csrf { disable() }`) or for specific paths (`csrf(c -> c.ignoringRequestMatchers("/api/**"))`). Reported on the affected POST/PUT/PATCH/DELETE endpoints, limited to the chain's `securityMatcher` when there is one. Common for token APIs, but still check it |
| `cors` | A `@CrossOrigin` annotation on the handler/controller, or a global `WebMvcConfigurer` mapping (`addMapping(...).allowedOrigins("*")`). Either relaxes the browser's same-origin rule for the endpoint. Wildcard origins (`*`), especially with credentials, are marked as permissive |
| `security-headers` | Spring's default response headers weakened: clickjacking protection off (`frameOptions().disable()`) or the whole header writer disabled (`headers().disable()` / `headers(HeadersConfigurer::disable)`) |
| `input-validation` | `@Valid` / `@Validated` applies Bean Validation to the request body. Handlers that take a `@RequestBody` without it stand out by not having the tag |

**Rust** (`rust_security`, covering Actix-Web, Axum/tower-http, Rocket, Loco, Warp, …). Rust frameworks turn on no protections by default. The tagger records the ones actually wired up (`.wrap(..)`/`.layer(..)` middleware, or Loco's `config/*.yaml`) and marks risky settings.

| Tag | What it marks |
|---|---|
| `cors` | CORS middleware. Permissive configs (`Cors::permissive()`, `CorsLayer::very_permissive()`, `allow_any_origin`, `allow_origins: ["*"]`) are marked as a risk. Restricted allow-lists are recorded as informational |
| `rate-limit` | Request throttling (`actix-governor`, `tower_governor`, `actix-limitation`, tower's limit layers). It is mapped onto the scope it wraps, so you can see which routes have none |
| `security-headers` | Hardening response headers set on the route (HSTS, CSP, `X-Frame-Options`, `X-Content-Type-Options`, …) |
| `body-limit` | Request body size cap (DoS mitigation). A disabled limit (`DefaultBodyLimit::disable()`) is marked as a risk |

**Go** (`go_security`). Go turns none of this middleware on by default, so whether it is there, or missing on a state-changing route, is the signal. The tagger maps protective middleware onto each endpoint. It reads group-level `.Use(...)`, global wrappers, and inline route middleware in Echo, Gin, Fiber, Chi and others.

| Tag | What it marks |
|---|---|
| `csrf-protection` | CSRF middleware on the route (`middleware.CSRF` for Echo, `csrf.New` for Fiber, `csrf.Protect` for gorilla/csrf, gin-csrf, `nosurf`). Check cookie-authenticated state-changing routes that lack it |
| `security-headers` | Response-hardening middleware (Echo `middleware.Secure`, Fiber `helmet`, unrolled/gin-contrib `secure`) that sets HSTS / `X-Frame-Options` / nosniff / XSS protections |
| `rate-limit` | Throttling middleware (Echo `RateLimiter`, chi `Throttle`, Fiber/ulule `limiter`, go-chi/httprate, tollbooth). Shows which routes are open to brute force or abuse |
| `body-limit` | Request body size cap (Echo `BodyLimit`, gin-contrib/size), a DoS guard |
| `timeout` | Request-timeout middleware (Echo/chi `middleware.Timeout`, Fiber `timeout`), a guard against slow requests |
| `cors` | CORS middleware (Echo `middleware.CORS`, Fiber/gin-contrib/go-chi/rs `cors`, gorilla `handlers.CORS`). Known permissive constructors (`cors.Default()`, `cors.AllowAll()`) are marked as allowing all origins. This adds to the `cors` tagger, which looks at header params |
| `secure-cookies` | Cookie confidentiality/integrity middleware (Fiber `encryptcookie`) |
