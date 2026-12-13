+++
title = "Troubleshooting"
description = "Solutions for common issues when using OWASP Noir."
weight = 2
sort_by = "weight"

+++

{% mascot(mood="anger") %}
Something on fire? Start with the symptom below that matches. Most of these have a one-flag fix.
{% end %}

## No Endpoints Found

**Symptom:** Noir runs but reports 0 endpoints.

- Check that you are pointing to the correct directory: `noir scan ./your-app`
- Verify that your framework is supported: `noir list techs`
- Check the detection step in the log. It lists each detected technology. If it says `No technologies detected`, name the framework yourself with `-t`: `noir scan . -t rails`
- If your framework is not supported, use [AI-Powered Analysis](@/get_started/ai_power/index.md) to detect endpoints
- Look for `Skipped N media/large files out of M total files` in the log. Source files over 10MB and specification documents (OpenAPI and the like) over 64MB are skipped. Raise the limits with `NOIR_MAX_FILE_SIZE` and `NOIR_MAX_SPEC_FILE_SIZE`: `NOIR_MAX_SPEC_FILE_SIZE=128MB noir scan .`
  (the value is a byte count such as `5242880` or uses a unit such as `500K`, `5MB`, `1G`; a value Noir cannot read keeps the default, and the specification limit never drops below `NOIR_MAX_FILE_SIZE`)

## Scan Takes Too Long

**Symptom:** Noir takes a long time on large codebases.

- Use `--only-techs` to run just those detectors and skip the rest: `noir scan . --only-techs rails`
  (`--techs` is different: it adds techs to the analyzer set without narrowing detection)
- Use `--exclude-techs` to skip the analyzers of detected frameworks you don't need (the log marks them `(skip)`)
- Use `--exclude-path` to skip vendored or generated trees: `--exclude-path "vendor/*,**/node_modules/**"`
- AI responses are cached, so repeat runs on the same code are faster
- `NOIR_PARSE_TIMEOUT_MS` limits how long tree-sitter may spend parsing one file (default `10000`, 10 seconds). A file that runs over is left out and the scan continues. A lower value gives up on slow files sooner, but endpoints in those files are missed
- `NOIR_PARSER_MAX_DEPTH` limits how far import-following goes: it caps how deep Flask and Quart analysis follows imports and how deep Symfony YAML route imports are expanded (no limit by default). For Flask and Quart, `0` reads only the starting file and `1` also reads its direct imports. For Symfony, starting from a root `routes.yaml`, `0` stops before `a.yaml`, and `1` allows `a.yaml` but not `b.yaml` in a `routes.yaml → a.yaml → b.yaml` chain. A lower value is faster, but endpoints behind deeper imports can be missed. This controls expansion of nested YAML imports; it does not limit file discovery or all PHP controller scans

## AI Provider Connection Errors

**Symptom:** Errors when using `--ai-provider`.

- Check the API key you passed in `NOIR_AI_KEY`, `--ai-key-file`, or `--ai-key`
- For local providers (Ollama, vLLM, LM Studio), check that the server is running
- Check the provider's default host in the [AI Providers](@/usage/ai_providers/_index.md) table
- For custom endpoints, use the full URL: `--ai-provider=http://your-server:port`
- For ACP providers, set `NOIR_ACP_RAW_LOG=1` to see the agent's raw logs

**Symptom:** The AI analysis stalls, or gives up while the model is still working.

- Requests fail after `NOIR_AI_CONNECT_TIMEOUT` (default 10s) if the host is unreachable, and after `NOIR_AI_TIMEOUT` (default 300s) if the provider accepts the request but never answers
- Raise `NOIR_AI_TIMEOUT` when a slow local model legitimately needs longer to generate; lower `--ai-max-token` to send smaller bundles instead
- Rate limits (HTTP 429) and transient gateway errors (502, 503, ...) are retried with backoff, up to three attempts in total. If warnings persist, reduce `--concurrency` or cap the run with `--ai-max-requests`
- If a proxy or gateway drops connections that sit idle while the model generates, add `--ai-stream` (OpenAI-compatible providers)

## Scan Uses Too Much Memory

**Symptom:** Noir uses a lot of memory on a large repository.

- Analyzers share a cache of file contents, limited to 512MB by default. Lower the limit with `NOIR_CONTENT_CACHE_MAX_MB` (in megabytes): `NOIR_CONTENT_CACHE_MAX_MB=128 noir scan .`
- Set `NOIR_CONTENT_CACHE_MAX_MB=0` or `NOIR_CONTENT_CACHE_DISABLE=true` to turn the cache off. Every read then goes to disk
- A smaller cache uses less memory, but the scan can get slower

## Docker Permission Issues

**Symptom:** Permission denied errors when running via Docker.

- Check that your directory is mounted correctly: `docker run --rm -v $(pwd):/tmp ghcr.io/owasp-noir/noir:latest noir scan /tmp`
- On SELinux systems, add `:z` to the volume mount: `-v $(pwd):/tmp:z`

## Shell Completion Not Working

**Symptom:** Tab completion doesn't work after installation.

- If you installed with Homebrew (`brew install noir` or the `owasp-noir/noir` tap), completions are set up automatically for bash, zsh and fish. Open a new shell
- For manual setup, see [Shell Completions](@/usage/configurations/shell-completion/index.md)
- After setting up, restart your shell or run `source ~/.zshrc` (or equivalent)

## Still Need Help?

- Open a [GitHub Issue](https://github.com/owasp-noir/noir/issues)
- See [other ways to reach the team](@/contributing/contributors/index.md#get-in-touch)
