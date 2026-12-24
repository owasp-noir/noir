#!/bin/sh
# Run a compile while holding one of a few machine-wide slots.
#
# The spec compiler can exceed 14 GiB RSS on Linux. Limiting concurrent
# builds across worktrees avoids swapping without reducing the number of
# threads available to an individual compile.
#
#   scripts/compile_gate.sh crystal build spec/suite.cr -o bin/noir_spec
#
# NOIR_COMPILE_SLOTS overrides the default slot count (0 disables the gate).
# Slots live under $TMPDIR, so every worktree of the same user shares them.
# A slot whose holder died is reclaimed by the next waiter.
#
# The gate uses mkdir for macOS compatibility. Two waiters reclaiming the same dead slot can briefly
# admit an extra compile.
set -eu

# Two suite builds can exhaust a 24 GiB runner. Budget 15 GiB per slot
# on Linux, using the lower of physical RAM and a cgroup v2 container cap.
# Keep the two-slot default when no limit is known.
slots=${NOIR_COMPILE_SLOTS:-}
if [ -z "$slots" ]; then
  slots=2
  two_slots_kb=$((30 * 1024 * 1024))
  if [ -r /proc/meminfo ]; then
    total_kb=$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo)
    if [ "${total_kb:-0}" -gt 0 ] && [ "$total_kb" -lt "$two_slots_kb" ]; then
      slots=1
    fi
  fi
  if [ -r /sys/fs/cgroup/memory.max ]; then
    limit=$(cat /sys/fs/cgroup/memory.max)
    if [ "$limit" != max ] && [ "$limit" -lt "$((two_slots_kb * 1024))" ]; then
      slots=1
    fi
  fi
fi
[ "$slots" -gt 0 ] || exec "$@"

dir="${TMPDIR:-/tmp}/noir-compile-gate"
mkdir -p "$dir"

held=""
announced=0
while [ -z "$held" ]; do
  i=0
  while [ "$i" -lt "$slots" ]; do
    slot="$dir/slot$i"
    if mkdir "$slot" 2>/dev/null; then
      echo $$ > "$slot/pid"
      held="$slot"
      break
    fi
    pid=$(cat "$slot/pid" 2>/dev/null || true)
    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
      rm -rf "$slot"
      continue
    fi
    i=$((i + 1))
  done
  if [ -z "$held" ]; then
    if [ "$announced" -eq 0 ]; then
      echo "[compile-gate] $slots compile(s) already running; waiting (NOIR_COMPILE_SLOTS=$slots)" 1>&2
      announced=1
    fi
    sleep 1
  fi
done

trap 'rm -rf "$held"' EXIT
trap 'exit 130' INT TERM
"$@"
