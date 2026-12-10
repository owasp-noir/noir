+++
title = "Access Matrix"
description = "A Markdown table of which callers can reach each endpoint, read from the guards Noir finds in source."
weight = 5
sort_by = "weight"

+++

`-f access-matrix` prints a Markdown table with one row per endpoint and one column per kind of caller.

{% mascot(mood="shield") %}
Each cell says whether that caller passes the guards Noir found on the route.
{% end %}

## Usage

```bash
noir scan . -f access-matrix --no-log
```

The matrix is built from tags, so this format runs every tagger unless you pick taggers yourself with `-T` or `--use-taggers`. The log shows `Running all taggers (implied by -f access-matrix).`

## Example output

```
| Endpoint | `anonymous` | `authenticated` | `role:ADMIN` | `role:MANAGER` | `role:USER` | Requires |
| --- | --- | --- | --- | --- | --- | --- |
| `DELETE /api/admin/users/{id}` | - | - | Y | - | - | `role:ADMIN` |
| `POST /api/posts` | - | - | - | - | Y | `role:USER & authenticated` |
| `DELETE /api/posts/{id}` | - | - | Y | Y | - | `(role:ADMIN \| role:MANAGER) & authenticated` |
| `POST /api/reports` | - | - | P | P | - | `role:ADMIN & role:MANAGER` |
| `GET /posts/:id` | - | ? | ? | ? | ? | `authenticated & unresolved` |
| `GET /api/public/health` | Y | Y | Y | Y | Y | no guard found |

Y allowed, P needs additional values, - denied, ? unknown (a guard noir could not read)
```

## Columns

| Column | Meaning |
|---|---|
| `anonymous` | A caller who is not signed in. |
| `authenticated` | A signed-in caller with no role, permission, or scope. |
| `role:X`, `permission:X`, `scope:X` | A signed-in caller who holds exactly that one value. Noir adds a column for every value that some endpoint in the scan requires. |
| Requires | The requirement Noir read, described below. |

## Cells

| Mark | Meaning |
|---|---|
| `Y` | The caller passes every guard Noir found. |
| `P` | This value satisfies one condition. The caller needs additional recorded values to pass every guard. |
| `-` | At least one guard rejects the caller. |
| `?` | No guard rejects the caller, but one guard is `unresolved`, so Noir cannot say. |

A `-` wins over a `?`. If one guard rejects the caller, the cell is `-` even when another guard is unknown.

## The Requires column

The requirement is a list of conditions that must all hold, joined with `&`. A condition in parentheses holds when any of its values does, joined with `|`.

- `unresolved` is a guard that Noir saw but could not read, such as a bean call, a constant from another file, or a custom guard class. The JSON output keeps the source text of each one in the tag's `requires` field.
- `deny` is a guard that rejects every caller, such as Spring `denyAll()`. Every cell in its row is `-`.
- `no guard found` means Noir found no guard on the route. It does not mean the route is public by declaration. A route that the source marks as open to anonymous callers, such as a Quarkus `@PermitAll` method that Noir tags `anonymous`, shows `anonymous` here instead.

## Where the requirement comes from

Noir reads the requirement from the endpoint's tags:

- A tag with a `requires` field (see [JSON output](../json/)) gives its conditions as written. The table below lists what fills it.
- An `auth` tag without one reads as `authenticated & unresolved`. The tag says a guard exists, but not what it checks.
- An `authz` tag without one reads as `unresolved`.
- An `anonymous` tag reads as `anonymous`. It does not lift a guard from another tag: a route whose handler admits anonymous callers but whose filter chain requires a sign-in still shows `-` in the `anonymous` column.

| Source | Read into the requirement |
|---|---|
| Spring Security | `@PreAuthorize` and `@PostAuthorize` expressions, `@Secured`, `@RolesAllowed`, filter-chain rules |
| NestJS | `@UseGuards`, global guards, `@Roles`, `@Permissions`, `@Scopes` |
| ASP.NET Core, FastEndpoints | `[Authorize]` roles and policies, `RequireAuthorization` (also at a route-builder extension's call site), Razor Pages and Blazor `[Authorize]` and page conventions, endpoint `Roles`, `Permissions` and `Scopes` |
| Django, Django REST framework | `login_required`, `permission_required`, the auth mixins, `permission_classes`, `LoginRequiredMiddleware` |
| Laravel | route, group and controller middleware, `can:`, Spatie roles and permissions, Sanctum and Passport scopes, `authorize()` |
| FastAPI | `fastapi.security` schemes, `Security(..., scopes=[...])`, role checks in dependencies |
| Jakarta REST / Jersey | JSR-250 roles, with an unresolved alternative when enforcement cannot be established |
| Quarkus, Micronaut | `@RolesAllowed`, `@Authenticated`, `@PermissionsAllowed`, `quarkus.http.auth.permission.*` policies, `@Secured` |
| Vert.x, Vaadin, Dropwizard | vertx-web authentication and authorization handlers, `@RolesAllowed` / `@PermitAll` / `@AnonymousAllowed`, a required `@Auth` principal |
| Express, Hono | Passport, `express-jwt`, `express-oauth2-jwt-bearer`, `express-jwt-authz`, `express-basic-auth`, and Hono's `jwt`, `bearerAuth` and `basicAuth`, across the whole middleware chain |
| Ruby on Rails | `before_action` chains, Devise `authenticate_*!` and route blocks, Rolify `has_role?`, CanCanCan `authorize!` |
| Flask | Flask-Login, Flask-JWT-Extended, Flask-Security, Flask-HTTPAuth and Flask-AppBuilder decorators, `before_request` hooks |
| Tornado, Sanic, Odoo, Frappe, Chalice, Home Assistant | `@tornado.web.authenticated`, sanic-jwt `@protected` and `@scoped`, `auth=`, `allow_guest=`, `authorizer=`, `requires_auth` |
| Symfony | `#[IsGranted]`, `@Security`, `access_control` in `security.yaml` |
| Drupal, WordPress, Nextcloud, Yii, CakePHP | route `_permission` and `_role`, `permission_callback`, controller attributes, `AccessControl` rules, the Authentication component |
| Encore, Huma | `//encore:api` and `api({ auth, expose })` access, `Operation.Security` |
| Wasp | Generated CRUD authentication and declarations that admit anonymous callers |
| OpenAPI 2 and 3 | `security` schemes and scopes |
| Azure Functions, Serverless Framework | the auth level, the authorizer, `private` |

A value is read only where the source states it. What application code decides stays `unresolved`: a custom guard or policy, a constant from another file, a setting that can switch a guard off, a NestJS roles guard Noir could not read. Taggers for other frameworks, such as the Go router middleware taggers, Ktor and the Rust frameworks, record no requirement yet.

The format runs every tagger by default. With `--use-taggers` it adds the framework auth taggers to your list, because a matrix built without guard tags would show every route as open.

The conditions from all tags on an endpoint must all hold. When rows come from more than one project, a Project column tells them apart. The table leaves out outbound client calls (a Feign or `@HttpExchange` declaration), which the application calls and does not serve. Non-HTTP routes are included.
