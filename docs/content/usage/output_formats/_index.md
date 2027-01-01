+++
title = "Output Formats"
description = "The output formats Noir can emit: JSON, YAML, TOML, OpenAPI (OAS), SARIF, HTML, and more."
weight = 2
sort_by = "weight"

+++

Use `-f` to set the output format. Choose a format below to see the command and results for the same sample app.

{% output_example() %}{% end %}

## Choosing the Right Format

| Use Case | Recommended Format | Flag |
|---|---|---|
| Integration with scripts/tools | [JSON](json/) | `-f json` |
| Query a local report with SQL | [SQLite](more/#sqlite) | `-f sqlite -o report.db` |
| Publish CI test results | [JUnit XML](more/#junit-xml) | `-f junit` |
| Summarize a CI job | [Markdown Summary](more/#markdown-summary) | `-f markdown-summary` |
| CI/CD security reporting | [SARIF](sarif/) | `-f sarif` |
| API documentation generation | [OpenAPI](openapi/) | `-f oas3` |
| Quick endpoint testing | [cURL](curl/) / HTTPie / PowerShell | `-f curl` |
| Launching mobile entry points | [ADB](curl/#adb-android) (Android) / [simctl](curl/#simctl-ios) (iOS) | `-f adb` / `-f simctl` |
| Human-readable review | [YAML](yaml/) | `-f yaml` |
| Configuration-style output | [More](more/) (TOML) | `-f toml` |
| Import into Postman | [More](more/) (Postman Collection) | `-f postman` |
| Visual report sharing | [HTML](html/) | `-f html` |
| API structure visualization | [Mermaid](mermaid/) | `-f mermaid` |
| Who can reach each endpoint | [Access Matrix](access_matrix/) | `-f access-matrix` |
| Just list URLs or params | [More](more/) (Filters) | `-f only-url` |

## Request body coverage by format

Not every format turns every `param_type` into a wire body (✅ = emitted as a request body / multipart part, ➖ = kept on the endpoint record only, or not applicable):

| `param_type` | `json` / `yaml` / plain | `oas2` / `oas3` | `postman` | `curl` / `httpie` / `powershell` / HTML copy-as-curl |
|---|---|---|---|---|
| `json` | ✅ (typed field) | ✅ `application/json` | ✅ raw JSON | ✅ JSON body |
| `form` | ✅ (typed field) | ✅ urlencoded or multipart | ✅ `urlencoded` | ✅ urlencoded body |
| `file` | ✅ (typed field) | ✅ multipart `format: binary` | ✅ `formdata` file | ✅ multipart upload |
| `xml` | ✅ (typed field) | ✅ `application/xml` | ✅ raw XML (`<name/>` if empty) | ➖ not baked into the command; use OAS / Postman / JSON |

Details: [cURL](curl/#xml-request-bodies), [OpenAPI](openapi/), [Postman](more/#postman-collection).

## Available Formats

Every value `-f` accepts (`noir list formats` prints the same list):

| Format | Output | Page |
|---|---|---|
| `plain` | Plain text (default) | [More](more/) |
| `json`, `jsonl` | JSON, JSON Lines | [JSON and JSONL](json/) |
| `yaml` | YAML | [YAML](yaml/) |
| `toml` | TOML | [More](more/) |
| `csv`, `tsv` | Comma or tab-separated rows | [More](more/) |
| `sqlite` | SQLite database file (requires `-o`) | [More](more/#sqlite) |
| `junit` | JUnit XML report | [More](more/#junit-xml) |
| `markdown-summary` | Scan totals and breakdowns | [More](more/#markdown-summary) |
| `markdown-table` | Markdown table | [More](more/) |
| `access-matrix` | Markdown matrix of who can reach each endpoint | [Access Matrix](access_matrix/) |
| `sarif` | SARIF v2.1.0 | [SARIF](sarif/) |
| `html` | Self-contained HTML report | [HTML](html/) |
| `curl`, `httpie`, `powershell` | HTTP client commands | [HTTP Client Commands](curl/) |
| `adb`, `simctl` | Android / iOS launch commands for mobile entry points | [HTTP Client Commands](curl/#adb-android) |
| `oas2`, `oas3` | OpenAPI 2.0 (Swagger) / 3.x | [OpenAPI](openapi/) |
| `postman` | Postman collection | [More](more/) |
| `only-url`, `only-param`, `only-header`, `only-cookie`, `only-tag` | One value per line | [More](more/) |
| `mermaid` | Mermaid mindmap | [Mermaid](mermaid/) |
