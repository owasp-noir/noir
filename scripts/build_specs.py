"""Reuse the local spec binary across just invocations with unchanged inputs."""

import fcntl
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory

BINARY = Path("bin/noir_spec")


def tree_inputs(root, suffix=None):
    # rglob skips linked directories. Surface the links themselves so the
    # caller can disable reuse without walking cycles or external trees.
    for path in Path(root).rglob("*"):
        if path.is_symlink() or (path.is_file() and (suffix is None or path.suffix == suffix)):
            yield path


def inputs():
    yield Path(__file__)
    yield Path("shard.yml")
    yield Path("shard.lock")
    # src includes the YAML embedded by macros and the native build script,
    # headers and C sources. Objects are outputs of the link step.
    yield from (path for path in tree_inputs("src") if path.suffix != ".o")
    # The suite loads YAML testers and fixtures at runtime, including .cr
    # files inside fixture applications.
    yield from Path("spec").glob("*.cr")
    yield from Path("spec/functional_test").glob("*.cr")
    # Some unit specs also require Crystal code from scripts/.
    for root in ("spec/support", "spec/unit_test", "spec/functional_test/testers", "scripts"):
        yield from tree_inputs(root, ".cr")
    yield from Path("lib").glob("*/shard.yml")
    for root in Path("lib").glob("*/src"):
        yield from tree_inputs(root)


def fingerprint(flags):
    if os.getenv("CRYSTAL_PATH"):
        return None
    keys = ("CC", "CRYSTAL_OPTS", "CRYSTAL_LIBRARY_PATH", "LIBRARY_PATH",
            "PKG_CONFIG_PATH", "SDKROOT", "MACOSX_DEPLOYMENT_TARGET")
    env = {key: os.getenv(key) for key in keys}
    compiler = subprocess.check_output(["crystal", "--version"])
    digest = hashlib.sha256(compiler)
    digest.update(repr((os.getcwd(), shutil.which("crystal"), flags, env)).encode())
    for path in sorted(inputs()):
        if path.is_symlink():
            return None
        digest.update(os.fsencode(path) + b"\0")
        content = hashlib.sha256()
        with path.open("rb") as source:
            for chunk in iter(lambda: source.read(256 * 1024), b""):
                content.update(chunk)
        digest.update(content.digest())
    return digest.hexdigest()


def stamp(key):
    if not BINARY.is_file() or not os.access(BINARY, os.X_OK):
        return None
    info = BINARY.stat()
    return f"{key} {info.st_ino} {info.st_size} {info.st_ctime_ns}"


def build(flags):
    # Serialize requests for the same output before taking a machine-wide
    # compile slot. A second waiter can use the first one's completed build.
    with Path("bin/noir_spec.stamp").open("a+") as cache:
        fcntl.flock(cache, fcntl.LOCK_EX)
        cache.seek(0)
        key = fingerprint(flags)
        if key and os.getenv("NOIR_REBUILD_SPECS") != "1" and cache.read() == stamp(key):
            print(f"{BINARY} is up to date")
            return 0

        # Keep the previous binary usable until the replacement is complete.
        with TemporaryDirectory(dir="bin") as tmp:
            output = Path(tmp) / BINARY.name
            result = subprocess.run([
                "scripts/compile_gate.sh", "crystal", "build",
                "spec/suite.cr", "-o", output, *flags,
            ])
            if result.returncode:
                return result.returncode
            if key and key != fingerprint(flags):
                sys.exit("Spec inputs changed during compilation. Run just spec-build again.")
            output.replace(BINARY)
        cache.truncate(0)
        if key:
            cache.write(stamp(key))
        return 0


if __name__ == "__main__":
    sys.exit(build(sys.argv[1:]))
