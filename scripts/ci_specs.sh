#!/usr/bin/env bash
# Each mode runs every example. Split checks independent groups like
# "just test", order checks shared state, and full does both.
set -euo pipefail

binary=${1:?expected a spec binary}
mode=${2:?expected split, order or full}
# Keep the default and random runs separate from the two tagged halves.
# A full job used to keep four copies of the suite in memory at once.
jobs=${NOIR_SPEC_JOBS:-2}
case "$jobs" in
  1|2) ;;
  *) echo "NOIR_SPEC_JOBS must be 1 or 2" >&2; exit 2 ;;
esac

logs=$(mktemp -d)
trap 'rm -rf "$logs"' EXIT

# Limit competition between parallel runners during garbage collection.
# Two markers include the calling thread. Leave the compiler untouched.
if [[ $OSTYPE == linux* ]]; then
  export GC_MARKERS="${GC_MARKERS:-2}"
fi

failed=0
names=()
pids=()

# A failing example must not prevent later groups from running.
finish_batch() {
  local i name
  for i in "${!pids[@]}"; do
    wait "${pids[i]}" || failed=1
    name=${names[i]}
    if [[ ${GITHUB_ACTIONS:-} == true ]]; then
      echo "::group::$binary ($name)"
      cat "$logs/$name.log"
      echo "::endgroup::"
    else
      echo "--- $name ---"
      cat "$logs/$name.log"
    fi
  done
  names=()
  pids=()
}

start_specs() {
  local name=$1
  shift
  if (( ${#pids[@]} == jobs )); then
    finish_batch
  fi
  names+=("$name")
  "$binary" "$@" > "$logs/$name.log" 2>&1 &
  pids+=("$!")
}

case "$mode" in
  order|full)
    start_specs default
    start_specs random --order random
    ;;
  split) ;;
  *) echo "Unknown spec mode: $mode" >&2; exit 2 ;;
esac
if [[ $mode != order ]]; then
  start_specs unit --tag '~functional'
  start_specs functional --tag functional
fi

finish_batch
exit "$failed"
