"""Reuse local spec binaries across just invocations with unchanged inputs."""

import fcntl
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory

SUITE = "spec/suite.cr"
DATA = "spec/functional_test/data_testers_spec.cr"


def tree_inputs(root, suffix=None):
    # Use the file type cached by scandir to avoid repeated stat calls.
    # Surface links to disable reuse without walking cycles or external trees.
    try:
        entries = os.scandir(root)
    except FileNotFoundError:
        return
    with entries:
        for entry in entries:
            if entry.is_symlink():
                yield Path(entry.path)
            elif entry.is_dir():
                yield from tree_inputs(entry.path, suffix)
            elif entry.is_file():
                path = Path(entry.path)
                if suffix is None or path.suffix == suffix:
                    yield path


def inputs(entry):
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
    yield from tree_inputs("spec/support", ".cr")
    # The standalone YAML runner does not require handwritten examples.
    if entry == SUITE:
        # Some unit specs also require Crystal code from scripts/.
        for root in ("spec/unit_test", "spec/functional_test/testers", "scripts"):
            yield from tree_inputs(root, ".cr")
    yield from Path("lib").glob("*/shard.yml")
    for root in Path("lib").glob("*/src"):
        yield from tree_inputs(root)


def fingerprint(entry, flags):
    if os.getenv("CRYSTAL_PATH"):
        return None
    keys = ("CC", "CRYSTAL_OPTS", "CRYSTAL_LIBRARY_PATH", "LIBRARY_PATH",
            "PKG_CONFIG_PATH", "SDKROOT", "MACOSX_DEPLOYMENT_TARGET")
    env = {key: os.getenv(key) for key in keys}
    compiler = subprocess.check_output(["crystal", "--version"])
    digest = hashlib.sha256(compiler)
    digest.update(repr((os.getcwd(), shutil.which("crystal"), entry, flags, env)).encode())
    buffer = memoryview(bytearray(256 * 1024))
    for path in sorted(inputs(entry)):
        if path.is_symlink():
            return None
        digest.update(os.fsencode(path) + b"\0")
        content = hashlib.sha256()
        with path.open("rb", buffering=0) as source:
            for size in iter(lambda: source.readinto(buffer), 0):
                content.update(buffer[:size])
        digest.update(content.digest())
    return digest.hexdigest()


def stamp(binary, key):
    if not binary.is_file() or not os.access(binary, os.X_OK):
        return None
    info = binary.stat()
    return f"{key} {info.st_ino} {info.st_size} {info.st_ctime_ns}"


def build(flags):
    if flags[:1] == ["--data-only"]:
        entry, binary = DATA, Path("bin/noir_data_spec")
        flags = flags[1:]
    else:
        entry, binary = SUITE, Path("bin/noir_spec")

    # Serialize requests for the same output before taking a machine-wide
    # compile slot. A second waiter can use the first one's completed build.
    with binary.with_suffix(".stamp").open("a+") as cache:
        fcntl.flock(cache, fcntl.LOCK_EX)
        cache.seek(0)
        key = fingerprint(entry, flags)
        if key and os.getenv("NOIR_REBUILD_SPECS") != "1" and cache.read() == stamp(binary, key):
            print(f"{binary} is up to date")
            return 0

        # Keep the previous binary usable until the replacement is complete.
        with TemporaryDirectory(dir="bin") as tmp:
            output = Path(tmp) / binary.name
            result = subprocess.run([
                "scripts/compile_gate.sh", "crystal", "build",
                entry, "-o", output, *flags,
            ])
            if result.returncode:
                return result.returncode
            if key and key != fingerprint(entry, flags):
                sys.exit("Spec inputs changed during compilation. Run just spec-build again.")
            output.replace(binary)
        cache.truncate(0)
        if key:
            cache.write(stamp(binary, key))
        return 0


if __name__ == "__main__":
    sys.exit(build(sys.argv[1:]))
