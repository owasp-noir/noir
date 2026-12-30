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

# Both fields we need occur near the start of their proc files. Read the
# second column into proc_value without spawning awk or grep per slot.
read_proc_field() {
  while read -r key proc_value _; do
    [ "$key" != "$1" ] || return 0
  done 2>/dev/null < "$2"
  return 1
}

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
  if [ "$slots" -gt 1 ] && read_proc_field MemTotal: /proc/meminfo; then
    if [ "${proc_value:-0}" -gt 0 ] && [ "$proc_value" -lt "$two_slots_kb" ]; then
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

stale_slot() {
  # A missing pid can mean the owner is still publishing its slot.
  pid=""
  IFS= read -r pid 2>/dev/null < "$slot/pid" || :
  case "$pid" in ''|*[!0-9]*|0) return 1 ;; esac
  if kill -0 "$pid" 2>/dev/null; then
    # Linux keeps an exited child visible to kill -0 until it is reaped.
    read_proc_field State: "/proc/$pid/status" && [ "$proc_value" = Z ]
  else
    # A process owned by another user may exist but reject the signal.
    [ ! -d "/proc/$pid" ]
  fi
}

# Never overwrite an open descriptor passed through to the build command.
use_flock=0
if [ -d /proc/self ] && [ ! -L "/proc/$$/fd/9" ] && command -v flock >/dev/null 2>&1; then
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
  stale_slot || return 1

  # Elect one successor even without flock. Reuse the directory in place:
  # deleting it here could remove a different waiter's newly acquired slot.
  # The marker leaves with the slot, and a later owner has its own PID.
  mkdir "$slot/claim-$pid" 2>/dev/null || return 1
  current=""
  IFS= read -r current 2>/dev/null < "$slot/pid" || :
  [ "$current" = "$pid" ]
}

# Give short jobs a cheap retry before starting a watcher. Keep the
# directory-only path for older kernels and worktrees without the helper.
delay=0.05
retry=0
queued=0
waiter=""
if [ "$slots" -gt 1 ] && [ "$use_flock" -eq 1 ] && [ ! -L "/proc/$$/fd/8" ]; then
  delay=0.01
  waiter="${0%/*}/wait_for_compile.py"
fi

wait_for_slot() {
  if [ "$queued" -eq 1 ]; then
    # The queue leader can retry cheaply for short bursts without
    # waking every other waiter or starting an interpreter.
    if [ "$retry" -eq 0 ] && sleep 0.02 2>/dev/null; then
      retry=1
      return 0
    fi
    retry=0
    # Wait for any holder to exit, then recheck all slots under their own locks.
    python3 -IS "$waiter" "$dir" "$slots" 8>&- && return 0
    exec 8>&-
    queued=0
    waiter=""
    return 0
  fi
  if [ -n "$waiter" ] && [ "$retry" -ne 0 ]; then
    # One watcher per limit. Another slot may already be free by the
    # time we get the lock, so rescan before starting the helper.
    retry=0
    if [ "$use_flock" -eq 1 ] && [ -r "$waiter" ] && command -v python3 >/dev/null 2>&1; then
      exec 8>>"$dir/wait-$slots.lock"
      if flock 8; then
        queued=1
        return 0
      fi
      exec 8>&-
    fi
    waiter=""
    return 0
  fi
  # Check directory releases more often than stale owners.
  if sleep "$delay" 2>/dev/null; then
    delay=0.25
    retry=$(((retry + 1) % 4))
  else
    sleep 1
  fi
}

held=""
while [ -z "$held" ]; do
  i=0
  while [ "$i" -lt "$slots" ]; do
    slot="$dir/slot$i"
    i=$((i + 1))
    # Between full checks, looking for a free directory needs no subprocess.
    if [ -d "$slot" ]; then
      [ "$retry" -eq 0 ] || continue
      # Skip busy slots without forking flock. Recheck before claiming.
      # The single-slot path blocks on its lock instead.
      if [ "$slots" -gt 1 ]; then
        stale_slot || continue
      fi
    fi
    if [ "$use_flock" -eq 1 ] && ! lock_slot; then
      continue
    fi
    if claim_directory; then
      held="$slot"
      break
    fi
    if [ "$use_flock" -eq 1 ]; then
      exec 9>&-
    fi
  done
  if [ -z "$held" ]; then
    announce_wait
    wait_for_slot
  fi
done

trap 'rm -rf "$held"' EXIT
trap 'exit 130' INT TERM
echo $$ > "$held/pid"
if [ "$queued" -eq 1 ]; then
  exec 8>&-
fi
if [ "$use_flock" -eq 1 ]; then
  # A background child must not keep the gate's lock alive.
  "$@" 9>&-
else
  "$@"
fi
