#!/usr/bin/env bash
# ============================================================================
# GitHub Action entrypoint — end-to-end smoke test
# ============================================================================
#
# Drives github-action/entrypoint.sh inside an image built from the CURRENT
# tree, the same way action.yml's `docker run` step does, then asserts on the
# $GITHUB_OUTPUT contract (`endpoints` / `passive_results`).
#
# Why this exists: the composite action `docker pull`s a *pre-built,
# published* image, so entrypoint.sh would have no CI coverage and changes to
# it would ship untested. ci.yml's build-docker job runs this harness against
# the image each of its legs has just built (amd64 and arm64). It is also the
# local reproduction tool for entrypoint output-contract bugs.
#
# Usage:
#   docker build -f packaging/docker/Dockerfile -t noir-action:local .
#   github-action/test-entrypoint.sh noir-action:local
set -euo pipefail

IMAGE="${1:?usage: test-entrypoint.sh <image-tag>}"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FIXTURE="$REPO_ROOT/spec/functional_test/fixtures/crystal"

fail_count=0
note_pass() { printf '    \033[32m✓\033[0m %s\n' "$1"; }
note_fail() { printf '    \033[31m✗\033[0m %s\n' "$1"; fail_count=$((fail_count + 1)); }

# Run entrypoint.sh in the image the way action.yml does: mount an isolated
# workspace (root-owned container writes stay out of the checkout), point the
# container's $GITHUB_OUTPUT at a workspace file so we can read the promoted
# outputs back, and forward INPUT_* env. Echoes the workspace dir on success,
# or "__FAILED__ <dir>" if the container exited non-zero.
run_action() {
  local scenario="$1"; shift
  local ws; ws="$(mktemp -d)"
  cp -R "$FIXTURE" "$ws/src"
  if docker run --rm \
      -v "$ws":/github/workspace \
      -w /github/workspace \
      -e GITHUB_OUTPUT=/github/workspace/.noir-output \
      -e INPUT_BASE_PATH="src" \
      "$@" \
      --entrypoint /entrypoint.sh \
      "$IMAGE" >"$ws/stdout" 2>"$ws/stderr"; then
    echo "$ws"
  else
    echo "__FAILED__ $ws"
  fi
}

gh_output() { cat "$1/.noir-output" 2>/dev/null || true; }

echo "==> image:   $IMAGE"
echo "==> fixture: ${FIXTURE#"$REPO_ROOT"/}"

# ---------------------------------------------------------------------------
# JSON contract (scenarios 1 and 5): json is the default, most-used format.
# ---------------------------------------------------------------------------
json_contract_scenario() {
  local label="$1" format="$2"
  echo "$label"
  local ws out total named ep pr
  ws="$(run_action "$format" -e INPUT_FORMAT="$format" -e INPUT_PASSIVE_SCAN=true)"
  if [[ "$ws" == __FAILED__* ]]; then
    note_fail "entrypoint exited non-zero"
    cat "${ws#__FAILED__ }/stderr" >&2 || true
  else
    out="$(gh_output "$ws")"
    # Every emitted line must be a `name=value` pair. A stray continuation
    # line means a multi-line value slipped into $GITHUB_OUTPUT, which breaks
    # the single-line `name=value` format GitHub expects.
    total=$(printf '%s\n' "$out" | grep -c . || true)
    named=$(printf '%s\n' "$out" | grep -cE '^(endpoints|passive_results)=' || true)
    if [[ "$total" -eq 2 && "$named" -eq 2 ]]; then
      note_pass "exactly 2 well-formed output lines"
    else
      note_fail "expected 2 name=value lines, got total=$total named=$named"
    fi
    ep="$(printf '%s\n' "$out" | sed -n 's/^endpoints=//p')"
    if printf '%s' "$ep" | jq -e '.endpoints | length >= 1' >/dev/null 2>&1; then
      note_pass "endpoints is single-line JSON with >=1 endpoint"
    else
      note_fail "endpoints is not valid JSON with a non-empty endpoints[]"
    fi
    pr="$(printf '%s\n' "$out" | sed -n 's/^passive_results=//p')"
    if printf '%s' "$pr" | jq -e 'type == "array"' >/dev/null 2>&1; then
      note_pass "passive_results is a JSON array"
    else
      note_fail "passive_results is not a JSON array"
    fi
  fi
}

json_contract_scenario "[1] format=json, passive_scan=true" json

# ---------------------------------------------------------------------------
# Scenario 2: non-JSON format (yaml) — outputs must degrade to the documented
# empty contract, never to malformed JSON that breaks a downstream `jq`.
# ---------------------------------------------------------------------------
echo "[2] format=yaml (non-JSON contract)"
ws="$(run_action yaml -e INPUT_FORMAT=yaml)"
if [[ "$ws" == __FAILED__* ]]; then
  note_fail "entrypoint exited non-zero"
  cat "${ws#__FAILED__ }/stderr" >&2 || true
else
  out="$(gh_output "$ws")"
  if grep -qxF 'endpoints=' <<<"$out"; then
    note_pass "endpoints is empty"
  else
    note_fail "endpoints should be empty for a non-JSON format"
  fi
  if grep -qxF 'passive_results=[]' <<<"$out"; then
    note_pass "passive_results is []"
  else
    note_fail "passive_results should be [] for a non-JSON format"
  fi
fi

# ---------------------------------------------------------------------------
# Scenario 3: diff_ref + fail_on. The workspace is a git repository whose
# only commit predates the fixture, so every endpoint is new. That exercises
# git inside the image (including the root-vs-runner "dubious ownership"
# refusal the entrypoint has to lift), the exit code a fail_on match ends
# with, and that the outputs are still written when it does.
# ---------------------------------------------------------------------------
# $1: label, $2: where the repository sits in the workspace ("." or a
# subdirectory, like `actions/checkout` with `path:`), $3: base_path.
diff_scenario() {
  local label="$1" repo_dir="$2" base="$3"
  echo "$label"
  local ws; ws="$(mktemp -d)"
  local repo="$ws/$repo_dir"
  local src="$ws/$base"
  mkdir -p "$src"
  touch "$src/.keep"
  git -C "$repo" init -q
  git -C "$repo" add -A
  git -C "$repo" -c user.email=ci@noir -c user.name=ci -c commit.gpgsign=false commit -q -m base
  local base_sha; base_sha="$(git -C "$repo" rev-parse HEAD)"
  cp -R "$FIXTURE/." "$src/"
  local rc=0
  docker run --rm \
    -v "$ws":/github/workspace \
    -w /github/workspace \
    -e GITHUB_OUTPUT=/github/workspace/.noir-output \
    -e INPUT_BASE_PATH="$base" \
    -e INPUT_FORMAT=json \
    -e INPUT_DIFF_REF="$base_sha" \
    -e INPUT_FAIL_ON=added \
    --entrypoint /entrypoint.sh \
    "$IMAGE" >"$ws/stdout" 2>"$ws/stderr" || rc=$?
  if [[ "$rc" -eq 3 ]]; then
    note_pass "exits 3 when fail_on matches"
  else
    note_fail "expected exit 3, got $rc"
    cat "$ws/stderr" >&2 || true
  fi
  local ep; ep="$(sed -n 's/^endpoints=//p' "$ws/.noir-output" 2>/dev/null || true)"
  if printf '%s' "$ep" | jq -e '(.added | length >= 1) and (.removed | length == 0)' >/dev/null 2>&1; then
    note_pass "diff document is written and lists the new endpoints as added"
  else
    note_fail "endpoints output is not a diff document with added endpoints"
  fi
}

diff_scenario "[3] diff_ref + fail_on=added" "." "src"
# The repository is not the mount point, so git's ownership check has to
# accept a repository root other than the working directory.
diff_scenario "[4] diff_ref with the repository in a subdirectory" "app" "app/src"

# JSONL is one object per line; the entrypoint must fold it into the same
# single-line document the json format produces.
json_contract_scenario "[5] format=jsonl, passive_scan=true" jsonl

# A key passed as a literal or through `vars.*` is not masked by GitHub, so
# neither the entrypoint's command echo nor noir's own output may print it.
# URL inputs keep their host but lose embedded credentials (userinfo and
# query values). probe_via without url makes noir stop at option validation,
# before any delivery, with a fixed proxy URL example on stderr.
echo "[6] ai_key / export_webhook and URL credentials are redacted from the log"
ws="$(run_action redact -e INPUT_AI_KEY=sk-noir-leak-check -e INPUT_EXPORT_WEBHOOK=http://127.0.0.1:9/hook-leak-check \
  -e INPUT_EXPORT_ES='http://elastic:es-leak-check@127.0.0.1:9' \
  -e INPUT_PROBE_VIA='http://proxy:proxy-leak-check@[::1]:9?token=proxy-query-leak-check' \
  -e INPUT_AI_PROVIDER='http://127.0.0.1:9/v1?key=provider-leak-check')"
ws="${ws#__FAILED__ }"
if grep -qxF '::add-mask::sk-noir-leak-check' "$ws/stdout" && grep -q 'Executing command:' "$ws/stdout" &&
  ! grep -qE 'Executing command:.*(sk-noir-leak-check|hook-leak-check)' "$ws/stdout"; then
  note_pass "command echo hides the secret values"
else
  note_fail "command echo printed a secret value (or was missing)"
fi
if grep -qF -- '--export-es http://***@127.0.0.1:9' "$ws/stdout" &&
  grep -qF -- '--probe-via http://***@[::1]:9?token=***' "$ws/stdout" &&
  ! grep -qE 'Executing command:.*(es-leak-check|proxy-leak-check|proxy-query-leak-check|provider-leak-check)' "$ws/stdout"; then
  note_pass "command echo hides credentials inside URL values"
else
  note_fail "command echo printed a credential from a URL value"
fi
# stdout minus the ::add-mask:: line, which has to carry the key itself.
leaks='sk-noir-leak-check|hook-leak-check|es-leak-check|proxy-leak-check|proxy-query-leak-check|provider-leak-check'
if grep -qF -- '--probe-via needs a target URL' "$ws/stderr" &&
  grep -qF -- '--probe-via http://127.0.0.1:8080 -u http://localhost:3000' "$ws/stderr" &&
  ! grep -qE "$leaks" "$ws/stderr" &&
  ! grep -vxF '::add-mask::sk-noir-leak-check' "$ws/stdout" | grep -qE "$leaks"; then
  note_pass "noir's stderr hides the proxy credentials"
else
  note_fail "noir's stderr printed a credential (or the probe_via error was missing)"
fi

echo "[7] only_techs, exclude_path and workspace-relative tagger_rules"
ws="$(mktemp -d)"
cp -R "$FIXTURE" "$ws/src"
mkdir "$ws/team rules"
cat >"$ws/team rules/action.yml" <<'YAML'
key: action_rule_check
name: Action rule check
summary: Test rule for the Action entrypoint
order: 1000
tag:
  tagger: Action
  description: |-
    Verifies an Action input can load a custom rule.
    The report preserves both lines.
match:
  path_segment: paren
YAML
if docker run --rm \
    -v "$ws":/github/workspace \
    -w /github/workspace \
    -e GITHUB_OUTPUT=/github/workspace/.noir-output \
    -e INPUT_BASE_PATH=src \
    -e INPUT_ONLY_TECHS=crystal_kemal,crystal_amber \
    -e INPUT_TAGGER_RULES='team rules/action.yml' \
    --entrypoint /entrypoint.sh \
    "$IMAGE" >"$ws/baseline-stdout" 2>"$ws/baseline-stderr"; then
  baseline="$(gh_output "$ws" | sed -n 's/^endpoints=//p')"
  if jq -e 'any(.endpoints[].details.code_paths[]?; .path | contains("kemal_callees/")) and
      any(.endpoints[].details.code_paths[]?; .path | contains("amber_callees/"))' <<<"$baseline" >/dev/null; then
    note_pass "baseline scan includes source paths from both excluded fixture directories"
  else
    note_fail "baseline scan did not include both fixture directories needed to test exclude_path"
  fi
else
  note_fail "baseline entrypoint scan exited non-zero"
  cat "$ws/baseline-stderr" >&2 || true
fi

rm -f "$ws/.noir-output"
if docker run --rm \
    -v "$ws":/github/workspace \
    -w /github/workspace \
    -e GITHUB_OUTPUT=/github/workspace/.noir-output \
    -e INPUT_BASE_PATH=src \
    -e INPUT_ONLY_TECHS=crystal_kemal,crystal_amber \
    -e INPUT_EXCLUDE_PATH='kemal_callees/**,amber_callees/**' \
    -e INPUT_TAGGER_RULES='team rules/action.yml' \
    --entrypoint /entrypoint.sh \
    "$IMAGE" >"$ws/stdout" 2>"$ws/stderr"; then
  ep="$(gh_output "$ws" | sed -n 's/^endpoints=//p')"
  if jq -e '(.scan_technologies | sort) == ["crystal_amber", "crystal_kemal"]' <<<"$ep" >/dev/null; then
    note_pass "auto-detection is limited to the two requested technologies"
  else
    note_fail "only_techs did not restrict auto-detection"
  fi
  if jq -e 'all(.endpoints[].details.code_paths[]?; .path | test("/(kemal_callees|amber_callees)/") | not)' <<<"$ep" >/dev/null; then
    note_pass "both exclude_path globs removed matching routes"
  else
    note_fail "exclude_path allowed routes from an excluded path"
  fi
  if jq -e 'any(.endpoints[]; .url == "/paren" and any(.tags[];
      .name == "action_rule_check" and
      .description == "Verifies an Action input can load a custom rule.\nThe report preserves both lines."))' <<<"$ep" >/dev/null; then
    note_pass "custom rule preserves its multiline tag description in the output"
  else
    note_fail "endpoints output did not preserve the custom tag and its description"
  fi
else
  note_fail "entrypoint exited non-zero"
  cat "$ws/stderr" >&2 || true
fi

echo
if [[ "$fail_count" -eq 0 ]]; then
  echo "All action entrypoint checks passed."
else
  echo "$fail_count action entrypoint check(s) failed." >&2
  exit 1
fi
