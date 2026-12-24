#!/usr/bin/env bash
# Run immediately after checkout. Include paths, file modes and blob IDs so
# even a rename of a required file changes the key. Hash the workflow too:
# it owns the build flags. Never use prefix matches for linked binaries.
set -euo pipefail

common=(.github/workflows/ci.yml scripts/ci_binary_keys.sh shard.yml shard.lock src)
key() {
  local target=$1 digest
  shift
  # Crystal embeds absolute __DIR__ paths, including the CLI fixture root.
  digest=$({ printf '%s\0' "$PWD"; git ls-files --stage -z -- "${common[@]}" "$@"; } | sha256sum)
  echo "$target=${digest%% *}"
}

# The suite also compiles helpers from scripts/. Fixtures (even .cr files)
# and YAML expectations are loaded from the current checkout at runtime.
key app
key spec 'scripts/*.cr' 'spec/*.cr' ':!spec/functional_test/fixtures/**'
