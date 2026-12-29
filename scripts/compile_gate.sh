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
# Keep the slot directories for worktrees with older scripts and for
# platforms without flock. When available, a file lock serializes claims
# and lets a single-slot waiter sleep until the previous build exits.
set -eu

# Two suite builds can exhaust a 24 GiB runner. Budget 15 GiB per slot
# on Linux, using the lower of physical RAM and a cgroup v2 container cap.
# Keep the two-slot default when no limit is known.
slots=${NOIR_COMPILE_SLOTS:-}
if [ -z "$slots" ]; then
  slots=2
  two_slots_kb=$((30 * 1024 * 1024))
  if [ -r /sys/fs/cgroup/memory.max ]; then
    read -r limit < /sys/fs/cgroup/memory.max
    if [ "$limit" != max ] && [ "$limit" -lt "$((two_slots_kb * 1024))" ]; then
      slots=1
    fi
  fi
  if [ "$slots" -gt 1 ] && [ -r /proc/meminfo ]; then
    total_kb=$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo)
    if [ "${total_kb:-0}" -gt 0 ] && [ "$total_kb" -lt "$two_slots_kb" ]; then
      slots=1
    fi
  fi
fi
if ! [ "$slots" -ge 0 ] 2>/dev/null; then
  echo "[compile-gate] NOIR_COMPILE_SLOTS must be a non-negative integer" >&2
  exit 2
fi
[ "$slots" -gt 0 ] || exec "$@"

dir="${TMPDIR:-/tmp}/noir-compile-gate"
[ -d "$dir" ] || mkdir -p "$dir"

announced=0
announce_wait() {
  if [ "$announced" -eq 0 ]; then
    echo "[compile-gate] $slots compile(s) already running; waiting (NOIR_COMPILE_SLOTS=$slots)" >&2
    announced=1
  fi
}

owner_exited() {
  # A missing pid can mean the owner is still publishing its slot.
  case "$1" in ''|*[!0-9]*|0) return 1 ;; esac
  if kill -0 "$1" 2>/dev/null; then
    # Linux keeps an exited child visible to kill -0 until it is reaped.
    [ -r "/proc/$1/status" ] && grep -q '^State:[[:space:]]*Z' "/proc/$1/status" 2>/dev/null
  else
    # A process owned by another user may exist but reject the signal.
    [ ! -d "/proc/$1" ]
  fi
}

use_flock=0
if [ -d /proc/self ] && command -v flock >/dev/null 2>&1; then
  use_flock=1
fi

lock_slot() {
  # Keep a stable inode even when the slot directory is removed.
  exec 9>>"$slot.lock"
  flock -n 9 && return 0
  if [ "$?" -ne 1 ]; then
    # Some filesystems don't support advisory locks. Keep using mkdir.
    use_flock=0
    exec 9>&-
    return 0
  fi
  # Another slot might be free. Never wait on just the first one.
  [ "$slots" -eq 1 ] || return 1
  announce_wait
  flock 9 || exit "$?"
}

claim_directory() {
  if [ ! -d "$slot" ]; then
    mkdir "$slot" 2>/dev/null
    return
  fi
  pid=""
  IFS= read -r pid 2>/dev/null < "$slot/pid" || :
  owner_exited "$pid" || return 1

  # Elect one successor even without flock. Reuse the directory in place:
  # deleting it here could remove a different waiter's newly acquired slot.
  # The marker leaves with the slot, and a later owner has its own PID.
  mkdir "$slot/claim-$pid" 2>/dev/null || return 1
  current=""
  IFS= read -r current 2>/dev/null < "$slot/pid" || :
  [ "$current" = "$pid" ]
}

held=""
delay=0.05
retry=0
while [ -z "$held" ]; do
  i=0
  while [ "$i" -lt "$slots" ]; do
    slot="$dir/slot$i"
    i=$((i + 1))
    # Between full checks, looking for a free directory needs no subprocess.
    if [ "$retry" -ne 0 ] && [ -d "$slot" ]; then
      continue
    fi
    if [ "$use_flock" -eq 1 ] && ! lock_slot; then
      continue
    fi
    if claim_directory; then
      held="$slot"
      break
    fi
    exec 9>&-
  done
  if [ -z "$held" ]; then
    announce_wait
    # Retry quickly for short jobs, then check for released slots every
    # quarter second. Recheck stale owners about once per second.
    if sleep "$delay" 2>/dev/null; then
      delay=0.25
      retry=$(((retry + 1) % 4))
    else
      sleep 1
    fi
  fi
done

trap 'rm -rf "$held"' EXIT
trap 'exit 130' INT TERM
echo $$ > "$held/pid"
# The gate owns the lock. A background child must not keep it alive.
"$@" 9>&-
