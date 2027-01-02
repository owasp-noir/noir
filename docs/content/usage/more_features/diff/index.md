+++
title = "Comparing Code with Diff Mode"
description = "Compare two versions of a codebase and see which endpoints were added, removed or changed."
weight = 2
sort_by = "weight"

+++

{% mascot(mood="binoculars") %}
Diff mode scans two versions of a codebase and reports which endpoints were added, removed or changed. Use it in code review or in CI.
{% end %}

```bash
noir scan <NEW_VERSION_PATH> --diff-path <OLD_VERSION_PATH>
```

## Diffing against a git revision

Inside a git repository you don't need a second checkout. `--diff-ref` takes any revision git understands (a branch, tag, commit or `HEAD~1`) and uses it as the old side:

```bash
# What does this branch add to the attack surface compared with main?
noir scan . --diff-ref main

# Only one service in a monorepo
noir scan ./services/billing --diff-ref origin/main -f json
```

Noir writes the files REF tracked under the scanned paths into a temporary directory, scans them as the old side, and deletes the directory when the scan ends. Your HEAD, index and working tree are left alone, and no git hooks run. Code paths of removed endpoints are reported under the path you passed, not the temporary directory.

Notes:

- The new side is the working tree as it is, including untracked files. The old side has only the files git tracked at REF.
- Every base path has to be inside the same repository. `--diff-ref` and `--diff-path` can't be used together.
- A base path that didn't exist at REF is scanned as empty, so everything under it shows up as added.
- CI checkouts are often shallow (`actions/checkout` fetches one commit by default). Fetch the revision first, for example with `fetch-depth: 0`, or Noir stops with an error that says so.

## Comparing saved reports

If CI already keeps a `noir scan -f json` report for each release, `noir diff` compares two of them. It needs neither source tree nor a git checkout, and it runs no analyzers:

```bash
noir scan . -T -f json -o v1.json    # at the old revision
noir scan . -T -f json -o v2.json    # at the new revision

noir diff v1.json v2.json
noir diff v1.json v2.json --fail-on removed,breaking -f markdown-table -o diff.md
```

The first report is the baseline. The result is what `noir scan --diff-path` prints for the same two scans, in the same formats (`plain`, `json`, `yaml`, `toml`, `markdown-table` and `sarif`), with the same `--fail-on` categories and exit codes. A report compared with itself has no changes.

Notes:

- A saved report can't be tagged afterwards. `auth-removed`, `access-widened`, and the tag and access lines of the report need both scans to run with `-T` or `--use-taggers`. Noir warns when only one report has tags from the auth taggers, and when `--fail-on` asks for one of those two categories and a report has none. You can ignore the warning if both were saved with `-T`, for example when the app has no auth.
- Analyzer errors recorded in either report are printed as warnings naming the file. In the report's `errors`, each message starts with the path of the report it came from. `--strict` exits with `2` when either report records one, or comes from a Noir release too old to record them.
- Only `-f json` reports are read. A JSONL stream, a diff report, or a report with a newer `schema_version` than this Noir reads stops the command with an error that says why (exit code `1`).
- A report without `schema_version` was written by a Noir release from before [report versioning](@/usage/output_formats/json/index.md#schema-and-versioning). It's read as version 1. Fields that release didn't write read as absent, so a comparison with a newer report can show changes that come from the upgrade rather than the code, and Noir warns about it. Releases before v1.6 recorded at most the project a route came from, so their routes are matched by URL and method, plus the project when both reports name one. Compare reports written by the same Noir release when you can.

## Output

### Plain Output

The default output groups changes into **Added** (new endpoints), **Removed** (deleted ones), and **Changed** (endpoints present in both versions whose parameters, request constraints, tags or access requirements differ). Endpoints are matched by URL and method, so a method change shows up as one Added plus one Removed. Each section renders endpoints in the standard plain format, and every Changed endpoint is followed by what changed:

```
───────────── ✚ Added (2) ─────────────

GET /
  ○ headers: 
    └── x-api-key

POST /update

──────────── ✖ Removed (1) ─────────────

GET /secret.html

──────────── ≠ Changed (2) ─────────────

GET /public?q=
  + query: q

GET /profile
  ! auth tag removed
```

### What counts as changed

- **Params** are compared by name and where they are sent (query, header, cookie, path, form, JSON body). A param that only changed its example or default value is not a change, since a client sends nothing different.
- **Tags** are compared by name. Tags come from taggers, so run the diff with `-T` (or `--use-taggers`) to see them.
- **`auth` removed**: when an endpoint had the `auth` tag before and doesn't now, the report puts `! auth tag removed` first. Check this one first in a review: a route that used to require login no longer does. The auth taggers only run with `-T` or `--use-taggers`, so enable one of them to get this line.
- **Access requirement**: each side's requirement is read from its guard tags, the same reading as [`-f access-matrix`](@/usage/output_formats/access_matrix/index.md). An endpoint is changed when the new requirement no longer implies an old one, even when its tag names are the same. The report shows `! access widened: no longer requires <clause>, from <declaration> (<old path>:<line>)`, then the new requirement. A guard noir can't read on both sides, whose text changed, shows as `~ access check changed: <declaration>`, since noir can't tell whether it still refuses the same callers. An unread guard that was dropped, or a role added to an `or`, counts as widened.

### Request compatibility

Use `--fail-on breaking` to check whether a client can still send the same request to an existing route. For example, changing a FastAPI model field from `locale: str = "en"` to `locale: str` means clients must now supply `locale`. Noir can read that change directly from the source or from two versions of an OpenAPI document.

```bash
noir scan . --diff-ref origin/main --fail-on breaking -f markdown-table
noir scan ./new --diff-path ./old --fail-on breaking,removed -f json
```

The text report shows `! breaking json: locale (string, optional → string, required)`. The Markdown report highlights the field in the Changed table. JSON and YAML include a `schema_changes` list on each affected record in `changes`. The example above produces this entry.

```json
{
  "name": "locale",
  "param_type": "json",
  "before": {"required": false, "data_type": "string"},
  "after": {"required": true, "data_type": "string"},
  "classification": "breaking"
}
```

- `breaking` covers new required fields, optional fields becoming required, incompatible types and narrower enums. A change from `number` to `integer` excludes fractional values.
- `compatible` includes optional additions, relaxed requirements, extra enum choices and widening `integer` to `number`. Reordering choices or changing only an example has no effect.
- `unverified` means the available metadata cannot establish compatibility, for example when a type becomes unknown or a declared field disappears. A missing field appears as a null side. A missing attribute on a present field means that detail is unknown.

Noir compares fields by name and location, treating `body` and `json` as the same location. It compares nested properties and array items. If only one side exposes the properties of an object, those field differences are unverified. A route counts once even if several fields break. Use `removed` alongside `breaking` to cover deleted routes.

### Which clients might need an update?

Scan the directory containing both the provider and its clients. Add `--diff-impact` to list direct callers of removed routes and routes with breaking request changes. Noir uses service links from the baseline, so a deleted route can still have callers.

```bash
noir scan . --diff-ref main --diff-impact -f markdown-table
noir scan ./new --diff-path ./old --diff-impact -f json
```

For example, if `POST /reports` now requires `locale`, the **Candidate callers** table might show the web service's `GET /export` handler calling it at `web/app.js:10`. A `path_exact` match means the paths agree. Check that line to see whether the client already sends `locale`. Candidates never change the `--fail-on` result.

JSON groups `consumer_impact` by provider route and `candidate_callers` by caller project. Each call includes its endpoint, match reason and any available file and line. With `evidence: "evaluated"`, an empty group means no callers matched. With `evidence: "unavailable"`, Noir lacked service links, for example because the provider had no project label or an explicit `--ai-context` selection excluded `sinks`.

### Finding endpoint owners with CODEOWNERS

Add `--codeowners` to match each endpoint's repository-relative source locations against the repository's `CODEOWNERS` file locally (no GitHub API calls or reviewer notifications). Noir follows GitHub's file precedence (`.github/CODEOWNERS`, `CODEOWNERS`, `docs/CODEOWNERS`) and last-matching-rule semantics, including rules with no owners that clear ownership.

```bash
noir scan ./services/billing --diff-ref main --codeowners -f markdown-table
noir scan . --diff-ref main --codeowners -f json
```

In JSON scan and diff reports, each matched endpoint carries an `ownership` array with distinct entries per matched source file (`path`, `owners`, `pattern`, and `source`). In Markdown diff reports, an `Owners` column displays each entry's owners and matched path, or `-` when unassigned. For removed routes, Noir uses the baseline revision's `CODEOWNERS` when available. Ownership never changes `--fail-on` results.

### JSON and YAML Output

Use `-f json` or `-f yaml` for structured output. It has three endpoint lists (`added`, `removed`, `changed`) and a `changes` list.

```json
{
  "added": [...],
  "removed": [...],
  "changed": [...],
  "changes": [
    {
      "method": "GET",
      "url": "/profile",
      "params_added": [],
      "params_removed": [{ "name": "token", "param_type": "header" }],
      "tags_added": [],
      "tags_removed": ["auth"],
      "auth_removed": true,
      "access_widened": [
        { "any_of": [{ "kind": "role", "value": "ADMIN" }], "source": "@PreAuthorize(\"hasRole('ADMIN')\")", "path": "src/AdminController.java", "line": 12 }
      ]
    }
  ],
  "errors": []
}
```

`changed` holds the endpoints as they are now. `changes` has one record per entry in `changed`, in the same order, saying what differs. `access_widened` lists the old clauses the new requirement no longer implies, and `access_unverified` the unread checks whose text changed. Each is left out when empty. `errors` lists analyzers that failed or skipped files on either side, in the same shape as `-f json`. An endpoint in `removed` may only be missing because of one of them.

### Markdown and SARIF Output

`-f markdown-table` renders the diff as a pull request comment: any analyzer failures, a count table, then the routes that lost auth, then the routes whose access widened, then one table each for added, removed and changed endpoints.

`-f sarif` reports the new attack surface for code scanning: added endpoints and new params as notes, lost auth, widened access and breaking request changes as warnings, and a changed unread check as a note. Removed endpoints are left out because they have no line in the reviewed code to point at. The other formats still list them.

`-f toml` works too. Any other `-f` falls back to the text diff with a warning.

## Failing CI on a Diff

`--fail-on` makes the scan exit with code `3` when the diff contains any of the listed categories, after the report is written:

```bash
noir scan . --diff-ref origin/main --fail-on auth-removed,added -f markdown-table -o diff.md
```

| Category | Fires when |
|---|---|
| `added` | an endpoint exists now that didn't at the old side |
| `removed` | an endpoint existed at the old side and doesn't now |
| `changed` | an endpoint on both sides has different params, request constraints, tags or access requirements |
| `breaking` | a matched route has at least one confirmed breaking request change |
| `auth-removed` | an endpoint had the `auth` tag and doesn't now |
| `access-widened` | an endpoint no longer requires something it required at the old side |

`access-widened` does not fire for an unread check whose text changed (`access_unverified`), only for a requirement that is gone. `auth-removed` and `access-widened` depend on the auth taggers. If you passed neither `-T` nor `--use-taggers`, Noir turns on all taggers. If your `--use-taggers` list has no auth tagger, Noir adds the auth taggers to it. The reason for the failure goes to stderr even with `--no-log`. Exit code `1` is still a usage error and `2` is `--strict`'s incomplete scan, which takes precedence over `3`.

The same check works locally from a git `pre-push` hook:

```bash
#!/bin/sh
exec noir scan . --diff-ref origin/main --fail-on auth-removed --no-log
```

For a complete pull request workflow, see [GitHub Action](../../github_action/).

In CI you can also feed only the `added` and `changed` endpoints to a DAST scanner, so it tests only the attack surface that changed.
