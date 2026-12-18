#!/usr/bin/env bash
# Validate real `noir scan -f json` reports against the published schema,
# docs/static/schemas/report-v1.schema.json (#4323).
#
# Scans each language directory of the functional fixtures with every
# optional report field switched on (taggers, passive scan, callees, AI
# context), then checks all reports with check-jsonschema. The unit spec
# spec/unit_test/output_builder/json_schema_spec.cr covers the fields these
# scans may not reach; this covers the values analyzers really emit.
#
# Usage: scripts/validate_report_schema.sh [fixture-dir ...]
#   NOIR_BIN          noir binary to run (default ./bin/noir)
#   CHECK_JSONSCHEMA  validator command (default check-jsonschema)
set -euo pipefail

# Resolve fixture arguments before moving to the repository root, so a path
# given relative to the caller's directory still points at the same place.
roots=()
for root in "$@"; do
  roots+=("$(cd "$root" && pwd)")
done

cd "$(dirname "$0")/.."
noir=${NOIR_BIN:-./bin/noir}
validator=${CHECK_JSONSCHEMA:-check-jsonschema}
schema=docs/static/schemas/report-v1.schema.json

if [[ ! -x "$noir" ]]; then
  echo "error: $noir not found; run \`just build\` first" >&2
  exit 1
fi
if ! command -v "${validator%% *}" > /dev/null; then
  echo "error: $validator not found; install it with \`pipx install check-jsonschema\`" >&2
  exit 1
fi

if [[ ${#roots[@]} -eq 0 ]]; then
  roots=(spec/functional_test/fixtures/*/)
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# A local rule, so the passive scan finds something without downloading
# the bundled rules.
mkdir "$work/rules"
cat > "$work/rules/schema-check.yml" << 'YAML'
id: schema-check-password
info:
  name: Password literal
  author: [noir]
  severity: high
  description: A line mentions a password.
  reference: [https://owasp-noir.github.io/noir/]
matchers-condition: or
matchers:
  - type: word
    patterns: [password]
    condition: or
category: secret
techs: ["*"]
YAML

reports=()
for root in "${roots[@]}"; do
  # Different fixture roots can share a basename (java/spring, kotlin/spring).
  report="$work/${#reports[@]}-$(basename "$root").json"
  # Without `--strict`, noir exits nonzero only when the scan itself fails;
  # `set -e` stops here then, since there is no report to validate.
  "$noir" scan "$root" -f json --no-log -T --include-callee --ai-context \
    -P --passive-scan-path "$work/rules" --passive-scan-no-update-check \
    > "$report"
  reports+=("$report")
done

# The base URI makes the schema's relative `$ref` to ai-context.schema.json
# resolve to this checkout rather than the published copy.
$validator --schemafile "$schema" --base-uri "file://$PWD/$schema" "${reports[@]}"
echo "Validated ${#reports[@]} report(s) against $schema"
