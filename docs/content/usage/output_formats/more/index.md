+++
title = "Additional Output Formats"
description = "Plain text, only-* filters, markdown-table, CSV, TSV, SQLite, JUnit XML, Markdown Summary, TOML, and Postman collections."
weight = 6
sort_by = "weight"

+++

## Plain Text (Default)

Without `-f`, Noir prints each endpoint followed by its parameters, grouped by where they travel in the request:

```bash
noir scan . --no-log
```

```
GET /
  ○ headers: 
    └── x-api-key

POST /query
  ○ cookies: 
    └── my_auth
  ○ body: 
    └── query
```

Add `--include` to show more per endpoint: `path` (source file and line), `techs` (the analyzer), and `callee` (functions the handler calls). `--verbose` turns on `--include path` (and all taggers).

```bash
noir scan . --no-log --include path,techs
```

```
GET /
  ○ headers: 
    └── x-api-key
  ○ tech: crystal_kemal
  ○ file: ./src/testapp.cr (line 3)
```

## Filtering with `only-*` Formats

Print one kind of value per line, with nothing else around it. Handy for piping into other tools.

### URLs Only

Query parameters are appended to the URL as `?name=`.

```bash
noir scan . -f only-url
```

```
/
/paren?kind=
/query
/token
/socket
/api/v1/users/:id
```

### Parameters Only

```bash
noir scan . -f only-param
```

```
kind
query
client_id
redirect_url
grant_type
```

### Headers Only

```bash
noir scan . -f only-header
```

```
x-api-key
Cookie
```

### Cookies Only

```bash
noir scan . -f only-cookie
```

```
my_auth
```

### Tags Only

Tags come from taggers, so add `-T`:

```bash
noir scan . -f only-tag -T
```

```
oauth
ssrf
websocket
idor
```

## Markdown Table

```bash
noir scan . -f markdown-table
```

```markdown
| Endpoint | Protocol | Params |
| -------- | -------- | ------ |
| `GET /` | http | `x-api-key (header)`  |
| `POST /query` | http | `my_auth (cookie)` `query (form)`  |
| `GET /token` | http | `client_id (form)` `redirect_url (form)` `grant_type (form)`  |
| `GET /socket` | ws | - |
```

## CSV and TSV

Use `-f csv` for spreadsheet imports or `-f tsv` for tab-separated shell pipelines. Both formats write a header even when the report is empty.

```bash
noir scan . -f csv --include path --no-log -o report.csv
noir scan . -f tsv --no-log | cut -f 1-3
```

The columns are `record_type`, `method`, `url`, `protocol`, `params`, `tags`, `project`, `technology`, `source`, `rule_id`, `severity` and `message`. Unused cells are empty.

- Each `endpoint` row lists parameter names and types, tags, projects and the primary technology. Add `--include path` to fill `source` with file locations.
- Each `passive_result` row gives the source location, rule ID, severity and rule name in `message`.
- Each `error` row gives the analyzer in `technology` and its error in `message`.

The summaries omit parameter values and matched text. Use JSON to retain the full model. These formats apply to scan reports. For comparisons, see the [diff formats](@/usage/more_features/diff/index.md).

Both writers quote fields containing the separator or a double quote and double embedded quotes. Control characters appear as `\xNN`, so each record occupies one line. A leading apostrophe protects spreadsheet cells that start with `=`, `+`, `-` or `@`, including full-width forms and prefixes after spaces.

## SQLite

Use `-f sqlite -o report.db` to save a queryable snapshot. The database goes directly to a regular file. No binary data goes to stdout. Close other connections first. Each successful run replaces the previous file. Noir refuses to replace a file with a journal, WAL or shared memory sidecar.

```bash
noir scan . -f sqlite --include path -o report.db
sqlite3 report.db 'SELECT method, count(*) FROM endpoints GROUP BY method ORDER BY method'
```

Noir writes the database in one transaction. The `sqlite3` command is only needed to run the example query. Check the schema version with `PRAGMA user_version` (currently 1).

| Table | Contents |
| --- | --- |
| `endpoints` | `id`, `method`, `url`, `protocol`, `technology` |
| `params` | `endpoint_id`, `position`, `name`, `param_type` |
| `tags` | `endpoint_id`, `position`, `name` |
| `projects` | `endpoint_id`, `name` |
| `sources` | `endpoint_id`, `position`, `path`, `line`. Requires `--include path` to populate. |
| `passive_results` | `id`, `rule_id`, `name`, `severity`, `file_path`, `line_number` |
| `errors` | `id`, `tech`, `message` |

Join child tables on `endpoint_id = endpoints.id`. IDs are local to a snapshot. Positions start at 1 and preserve repeated names. Parameter values and matched text are omitted.

## JUnit XML

```bash
noir scan . --no-log -f junit -o noir.xml
```

Publish `noir.xml` as a JUnit test report in CI. Each passive finding produces a failure with the rule, severity and source location. Each analyzer error produces an error case. If neither occurs, the suite has one passing case, even for an empty scan. The `endpoints` property records the endpoint count. Choosing this format does not enable passive scanning or change Noir's exit status.

## Markdown Summary

```bash
noir scan . --no-log -f markdown-summary >> "$GITHUB_STEP_SUMMARY"
```

Use this in a GitHub Actions step to append totals for endpoints, parameters, passive findings and analyzer errors. The report marks incomplete scans and groups counts by method and severity. Unrecognized labels share an `Other` row, keeping the summary short even for large projects. Use `-f markdown-table` for individual endpoints.

SQLite, JUnit XML and Markdown Summary are scan reports. For `--diff-path` and `--diff-ref`, choose a [diff format](@/usage/more_features/diff/index.md).

## TOML

```bash
noir scan . -f toml
```

```toml
[[endpoints]]
callees = []
url = "/"
method = "GET"
internal = false
details = { code_paths = [{ path = "./src/testapp.cr", line = 3 }], technology = "crystal_kemal" }
protocol = "http"
kind = ""
tags = []
params = [{ name = "x-api-key", value = "", param_type = "header", tags = [] }]

[[endpoints]]
callees = []
url = "/query"
method = "POST"
internal = false
details = { code_paths = [{ path = "./src/testapp.cr", line = 17 }], technology = "crystal_kemal" }
protocol = "http"
kind = ""
tags = []
params = [{ name = "my_auth", value = "", param_type = "cookie", tags = [] }, { name = "query", value = "", param_type = "form", tags = [] }]
```

Configuration-style output that's easy to skim in a terminal or paste into a project config. It carries the full endpoint model, including the `--include callee` and `--ai-context` fields when those flags are on. TOML can't write an empty array of tables, so `passive_results` and `errors` only show up when they have entries. In diff mode (`--diff-path` or `--diff-ref`), `-f toml` renders the diff in the same format.

## JSON Lines (JSONL)

JSONL (`-f jsonl`) is covered together with JSON on the [JSON and JSONL](../json/) page.

## Postman Collection

```bash
noir scan . -f postman -u https://api.example.com
```

Generates a Postman Collection v2.1 JSON file. Save the output and import it into Postman. The collection defines a `baseUrl` variable set from `-u` (`http://localhost` without it). Without `-u`, request URLs are written as `{{baseUrl}}/path`, so you can switch targets inside Postman.

Request bodies follow the parameter types Noir recorded:

- `json` becomes a raw JSON body.
- `form` becomes `urlencoded`.
- `file` (with any sibling form fields) becomes `formdata` with `type: file`.
- `xml` becomes a raw body with `Content-Type: application/xml`, and the Postman raw language is set to `xml`.

An empty `xml` param becomes a self-closing tag named after the param (`<body/>` when the name is `body`), so the Postman raw editor stays non-empty and the field remains visible. Without those body types, requests stay header/URL-only as in the sample below.

```json
{
  "info": {
    "name": "Generated by Noir",
    "schema": "https://schema.getpostman.com/json/collection/v2.1.0/collection.json"
  },
  "item": [
    {
      "name": "GET api.example.com/",
      "request": {
        "method": "GET",
        "header": [
          {
            "key": "x-api-key",
            "value": ""
          }
        ],
        "url": {
          "raw": "https://api.example.com/",
          "host": ["api", "example", "com"],
          "path": [],
          "protocol": "https"
        }
      }
    }
  ],
  "variable": [
    {
      "key": "baseUrl",
      "value": "https://api.example.com"
    }
  ]
}
```
