#!/usr/bin/env bash
set -eu
target=spec/functional_test/testers/"${1:?Missing tester}"
if [[ "${2:?Missing mode}" == one ]]; then
  if [[ -f "${target}_spec.yml" ]]; then
    target="${target}_spec.yml"
  else
    target="${target}_spec.cr"
  fi
elif [[ ! -d "$target" ]]; then
  echo "Unknown tester directory: $target" >&2
  exit 1
fi
set --
if [[ "$(uname -s)" == Linux ]]; then
  set -- --link-flags=-Wl,--no-export-dynamic
fi
if [[ "${OS:-}" != Windows_NT ]] && command -v python3 >/dev/null; then
  mkdir -p bin
  exec python3 scripts/build_specs.py --run "$target" "$@"
fi
if [[ -d "$target" ]]; then
  NOIR_SPEC_DATA_PATH="$target" scripts/compile_gate.sh crystal spec "$@" spec/functional_test/data_testers_spec.cr "$target"
elif [[ "$target" == *.yml ]]; then
  NOIR_SPEC_DATA_PATH="$target" scripts/compile_gate.sh crystal spec "$@" spec/functional_test/data_testers_spec.cr
else
  scripts/compile_gate.sh crystal spec "$@" "$target"
fi
