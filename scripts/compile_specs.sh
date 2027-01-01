#!/usr/bin/env bash
# Keep compiler memory settings local to this process, outside the spec runs.
set -eu
mkdir -p bin
set --
if [ "${NOIR_SPEC_DEBUG:-0}" != 1 ] && [ -z "${CRYSTAL_OPTS:-}" ]; then
    set -- --no-debug
fi
case "$(uname -s)" in
    Linux)
        if [ "${NOIR_SPEC_LOW_MEMORY:-auto}" != 0 ] && [ -z "${CRYSTAL_OPTS:-}" ]; then
            set -- "$@" --single-module
            if [ -z "${GC_INITIAL_HEAP_SIZE:-}" ] && [ -z "${GC_MAXIMUM_HEAP_SIZE:-}" ]; then
                export GC_INITIAL_HEAP_SIZE=2G GC_MAXIMUM_HEAP_SIZE=16G
            fi
            if [ "${NOIR_SPEC_LOW_MEMORY:-}" = 1 ]; then
                export GC_FREE_SPACE_DIVISOR="${GC_FREE_SPACE_DIVISOR:-32}" GC_MARKERS="${GC_MARKERS:-2}"
            else
                export GC_FREE_SPACE_DIVISOR="${GC_FREE_SPACE_DIVISOR:-8}"
            fi
        fi
        set -- "$@" --link-flags=-Wl,--no-export-dynamic
        ;;
    Darwin) set -- "$@" --link-flags=-Wl,-stack_size,0x2000000 ;;
esac

# The cached compiler requires POSIX file locking.
if [ "${OS:-}" != Windows_NT ] && command -v python3 >/dev/null; then
    exec python3 scripts/build_specs.py "$@"
fi
exec scripts/compile_gate.sh crystal build spec/suite.cr -o bin/noir_spec "$@"
