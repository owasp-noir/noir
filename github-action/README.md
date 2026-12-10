# OWASP Noir GitHub Action

This GitHub Action allows you to run OWASP Noir security analysis in your CI/CD pipeline to detect attack surfaces by static analysis.

> **For maintainers:** the action runs as a composite that `docker pull`s
> the pre-built `ghcr.io/owasp-noir/noir:<tag>` image (built from
> `packaging/docker/Dockerfile`) and invokes `entrypoint.sh` inside it. This
> directory used to host a sibling `Dockerfile` that pulled the main
> image and layered jq + entrypoint on top — that's now folded into
> that `Dockerfile` so there's a single image and no per-workflow
> Dockerfile build.

## Features

- **Endpoint Detection**: Automatically discovers endpoints in your application code
- **Multiple Output Formats**: Supports JSON, YAML, plain text, and other formats
- **Passive Security Scanning**: Detects potential security issues in your code
- **Technology Detection**: Automatically identifies frameworks and technologies
- **Comprehensive Coverage**: Supports multiple programming languages and frameworks

## Usage

### Basic Example

```yaml
name: Security Analysis
on: [push, pull_request]

jobs:
  noir-analysis:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v6

      - name: Run OWASP Noir
        id: noir
        uses: owasp-noir/noir@v1.5.0
        with:
          base_path: '.'
          output_file: 'noir-results.json'

      # Read the report file, never inline `'${{ ... }}'` into the shell.
      # `endpoints` is JSON derived from the scanned code, so on an untrusted
      # PR a crafted value could break out of the quotes and inject commands
      # into the runner. Passing it through `env:` is safe but can exceed
      # Linux's per-variable limit (about 128 KiB) on a large report.
      - name: Display results
        run: jq . noir-results.json
```

### Advanced Example

```yaml
name: Comprehensive Security Analysis
on: [push, pull_request]

jobs:
  security-scan:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v6

      - name: Run OWASP Noir with Passive Scanning
        id: noir
        uses: owasp-noir/noir@v1.5.0
        with:
          base_path: 'src'
          format: 'json'
          passive_scan: 'true'
          passive_scan_severity: 'medium'
          use_all_taggers: 'true'
          include_path: 'true'
          verbose: 'true'
          output_file: 'noir-results.json'

      - name: Process Results
        run: |
          echo "🔍 Endpoints discovered:"
          jq '.endpoints | length' noir-results.json

          echo "🚨 Security issues found:"
          jq '.passive_results | length' noir-results.json

      - name: Save detailed results
        uses: actions/upload-artifact@v4
        with:
          name: security-analysis-results
          path: noir-results.json
```

## Inputs

| Input | Description | Required | Default |
|-------|-------------|----------|---------|
| `base_path` | The base path to analyze for endpoints | Yes | `.` |
| `url` | Set base URL for endpoints | No | `` |
| `format` | Output format (json, yaml, plain, etc.) | No | `json` |
| `output_file` | Write results to file | No | `` |
| `techs` | Specify technologies to use | No | `` |
| `exclude_techs` | Specify technologies to exclude | No | `` |
| `passive_scan` | Enable passive security scanning | No | `false` |
| `passive_scan_severity` | Minimum severity level (critical, high, medium, low) | No | `high` |
| `use_all_taggers` | Activate all taggers for full coverage | No | `false` |
| `use_taggers` | Activate specific taggers | No | `` |
| `include_path` | Include file paths in results | No | `false` |
| `verbose` | Enable verbose output | No | `false` |
| `debug` | Enable debug messages | No | `false` |
| `concurrency` | Set concurrency level | No | `` |
| `exclude_codes` | Exclude HTTP response codes (comma-separated) | No | `` |
| `status_codes` | Display HTTP status codes | No | `false` |

## Outputs

| Output | Description |
|--------|-------------|
| `endpoints` | The full Noir result document (`{"endpoints": [...], "passive_results": [...], "errors": [...]}`) when `format` is `json` or `jsonl` (JSONL lines are folded into one document). Empty for plain / yaml / oas / mermaid / etc. |
| `passive_results` | JSON array of passive-scan findings when `format` is `json` / `jsonl`; otherwise `[]`. |

For non-JSON formats, set `output_file` to a path in the workspace (it is
relative to the workspace) and upload that file with
`actions/upload-artifact` instead of reading from
`steps.<id>.outputs.endpoints`. Without `output_file` the report goes to
`/tmp/noir_output.json` inside the action's container, which is gone once
the step ends.

## Supported Technologies

OWASP Noir supports analysis of applications built with:

- **Languages**: Crystal, Ruby, JavaScript/TypeScript, Python, PHP, Java, Go, C#, and more
- **Frameworks**: Rails, Sinatra, Express.js, Django, Flask, Laravel, Spring, Gin, ASP.NET, and many others
- **API Formats**: REST, GraphQL, gRPC
- **Frontend Frameworks**: React, Vue.js, Angular, Svelte

For a complete list, run: `noir list techs`

## Examples by Language/Framework

### Ruby on Rails

```yaml
- uses: owasp-noir/noir@v1.5.0
  with:
    base_path: '.'
    techs: 'rails'
    passive_scan: 'true'
```

### Node.js/Express

```yaml
- uses: owasp-noir/noir@v1.5.0
  with:
    base_path: 'src'
    techs: 'express'
    format: 'json'
```

### Python/Django

```yaml
- uses: owasp-noir/noir@v1.5.0
  with:
    base_path: '.'
    techs: 'django'
    passive_scan: 'true'
    passive_scan_severity: 'medium'
```

## Security Best Practices

1. **Enable Passive Scanning**: Use `passive_scan: 'true'` to detect security issues
2. **Set Appropriate Severity**: Use `passive_scan_severity` to control noise level
3. **Use All Taggers**: Enable `use_all_taggers: 'true'` for comprehensive analysis
4. **Include Paths**: Enable `include_path: 'true'` for easier issue tracking
5. **Save Results**: Use `actions/upload-artifact` to preserve analysis results
6. **Keep Credentials in Secrets**: Pass `ai_key` and any URL that embeds credentials (`url`, `ai_provider`, `probe_via`, `export_es`, `export_webhook`) from GitHub Secrets, e.g. `export_es: ${{ secrets.NOIR_ES_URL }}`. The runner prints the inputs in the step's `env:` block before the action starts and masks only `secrets.*` values there; the action's own redaction cannot reach that block

## Troubleshooting

### Common Issues

1. **No endpoints found**: Ensure `base_path` points to your source code directory
2. **Technology not detected**: Use `techs` input to specify your framework explicitly
3. **Large output**: Use `format: 'jsonl'` for streaming large results

### Debug Mode

Enable debug output for troubleshooting:

```yaml
- uses: owasp-noir/noir@v1.5.0
  with:
    base_path: '.'
    debug: 'true'
    verbose: 'true'
```

## License

This action is part of the OWASP Noir project and is licensed under the MIT License.

## Contributing

Contributions are welcome! Please see the [CONTRIBUTING.md](../.github/CONTRIBUTING.md) file in the main repository.
