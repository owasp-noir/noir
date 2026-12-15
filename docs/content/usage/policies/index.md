+++
title = "API policies"
description = "Check OpenAPI documentation and route versioning in one CI run."
weight = 3
+++

Save the following file as `.noir-policy.yml` in your project. Run `noir check --policy .noir-policy.yml .` from the project root. Noir reads a policy only when you name it with `--policy`.

```yaml
version: 1
rules:
  - id: public-api-documented
    match:
      url: "/public/**"
    require:
      seen_in: openapi
    severity: error
  - id: public-api-versioned
    match:
      url: "/public/**"
      seen_in: code
    require:
      url: "/public/v[0123456789]/*"
    severity: warning
```

The first rule requires OpenAPI documentation for public routes. The second warns when an implemented public route lacks a single-digit version segment such as `v1`. Adjust the URL pattern if your API uses another convention.

## Try the examples

From a Noir checkout with a built binary, run each command separately.

```sh
demo=spec/functional_test/fixtures/policy
./bin/noir check --policy "$demo/policy.yml" "$demo/clean"
./bin/noir check --policy "$demo/policy.yml" "$demo/warning"
./bin/noir check --policy "$demo/policy.yml" "$demo/error"
./bin/noir check --policy "$demo/policy.yml" "$demo/error" --exclude-techs oas2,oas3
```

| Directory | Expected result | Exit |
|---|---|---|
| `clean` | OpenAPI covers `GET /public/v1/books`. Both rules pass. | 0 |
| `warning` | OpenAPI covers `GET /public/books`. Only the version warning fires. | 0 |
| `error` | The document has an empty paths map. The same route produces a documentation error and a version warning. | 3 |
| `error` with both OpenAPI analyzers disabled | Documentation is unevaluated. The version warning still appears. | 2 |

## Version 1 rules

Use integer `version: 1` and a nonempty `rules` list. Each rule needs a unique `id` (ASCII letters, digits, dots, underscores or hyphens), `severity` (`error` or `warning`), and nonempty `match` and `require` mappings. Unknown fields, duplicate keys, custom YAML tags such as `!env` and invalid values stop the command before scanning.

- All `match` fields must match the same route. Other routes are outside the rule. For `method`, `protocol`, `tech` and `seen_in`, use a nonempty string or a YAML list of alternatives. Methods are case-insensitive tokens. Write `[GET, POST]` for two methods. For `tech`, use the exact key from `noir list techs`, such as `python_flask`. A scan alias such as `flask` is invalid here. Choose views from `code`, `spec`, `gateway` and `traffic`. A merged route retains all its technologies.
- `match.url`, `match.path` and `require.url` take one pattern each, including any literal commas. As in `noir query`, a pattern containing `*`, `?` or `[` is a glob. Otherwise it matches a substring. A star can cross slashes. A relative source path glob can start at any directory boundary.
- `require` accepts `url`, `seen_in` or both. Every requirement must pass. `require.seen_in` takes one value. Use `openapi` for an OAS 2 or 3 operation on the merged route, or `spec` for any specification technology, including gRPC.
- Missing route provenance, disabled analysis, unreadable documents or no usable documents can leave documentation unevaluated. An empty OpenAPI paths map is usable evidence. A recorded operation still counts if another file failed. With `spec`, a missing match needs specification evidence and no relevant scan failure. URL checks run independently.

## Use in CI

With Noir installed, run this step after checking out the project. The shell preserves the gate status and prints the JSON report even on failure.

```yaml
- name: Check API policy
  shell: bash
  run: |
    status=0
    noir check --policy .noir-policy.yml -f json . > policy.json || status=$?
    cat policy.json
    exit "$status"
```

One local scan uses built-in defaults. User scan configuration is ignored. Limit the scan explicitly with `--only-techs`, `--exclude-techs` or `--exclude-path`. All rules share the same results. Excluding every technology selected with `--only-techs` is a usage error, even when the two flags use different aliases.

A rule that selects no routes appears as `unmatched` in text and by ID in the JSON array `unmatched_rules`. This alone does not fail CI. Check the selector and scan scope if you expected matches. An unevaluated requirement means a route matched but Noir lacked evidence to check it.

The default text report and `-f json` include the rule ID, severity, method, URL, reason and available source path and line. JSON separates `violations`, `unevaluated` and `scan_errors`. Diagnostics go to stderr. Invalid input can stop the command before a report exists.

| Exit | Meaning |
|---|---|
| 0 | Complete run with no errors. Warnings alone pass. |
| 1 | Scan validation failed, for example due to a missing directory. |
| 2 | Invalid policy or command usage, an unevaluated requirement or a scan gap. |
| 3 | At least one error-level violation. This takes precedence over incomplete evidence after the full report is written. |
