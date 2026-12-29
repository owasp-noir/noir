"""Reuse local spec binaries across just invocations with unchanged inputs."""

import fcntl
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory

SUITE = "spec/suite.cr"
DATA = "spec/functional_test/data_testers_spec.cr"
TESTERS = Path("spec/functional_test/testers")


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
            elif entry.is_file() and (suffix is None or entry.name.endswith(suffix)):
                yield Path(entry.path)


def app_inputs():
    yield Path(__file__)
    yield Path("shard.yml")
    yield Path("shard.lock")
    # src includes the YAML embedded by macros and the native build script,
    # headers and C sources. Objects are outputs of the link step.
    yield from (path for path in tree_inputs("src") if path.suffix != ".o")
    yield from Path("lib").glob("*/shard.yml")
    for root in Path("lib").glob("*/src"):
        yield from tree_inputs(root)


def inputs(entry):
    yield from app_inputs()
    # The suite loads YAML testers and fixtures at runtime, including .cr
    # files inside fixture applications.
    yield from Path("spec").glob("*.cr")
    yield from Path("spec/functional_test").glob("*.cr")
    yield from tree_inputs("spec/support", ".cr")
    if entry != DATA:
        yield from tree_inputs(TESTERS, ".cr")
    if entry == SUITE:
        # Some unit specs also require Crystal code from scripts/.
        for root in ("spec/unit_test", "scripts"):
            yield from tree_inputs(root, ".cr")


def fingerprint(entry, flags, *, paths=None, unit_digests=None):
    """Hash all inputs, optionally separating unit files for split builds."""
    if os.getenv("CRYSTAL_PATH"):
        return None
    keys = ("CC", "CRYSTAL_OPTS", "CRYSTAL_LIBRARY_PATH", "LIBRARY_PATH",
            "PKG_CONFIG_PATH", "SDKROOT", "MACOSX_DEPLOYMENT_TARGET")
    env = {key: os.getenv(key) for key in keys}
    compiler = subprocess.check_output(["crystal", "--version"])
    digest = hashlib.sha256(compiler)
    digest.update(repr((os.getcwd(), shutil.which("crystal"), entry, flags, env)).encode())
    buffer = memoryview(bytearray(256 * 1024))
    for path in sorted(inputs(entry) if paths is None else paths, key=os.fspath):
        if path.is_symlink():
            return None
        content = hashlib.sha256()
        with path.open("rb", buffering=0) as source:
            for size in iter(lambda: source.readinto(buffer), 0):
                content.update(buffer[:size])
        if unit_digests is not None and str(path).startswith("spec/unit_test/"):
            unit_digests[str(path)] = content.digest()
            continue
        digest.update(os.fsencode(path) + b"\0")
        digest.update(content.digest())
    return digest.hexdigest()


def stamp(binary, key):
    if not binary.is_file() or not os.access(binary, os.X_OK):
        return None
    info = binary.stat()
    return f"{key} {info.st_ino} {info.st_size} {info.st_ctime_ns}"


def compile_specs(entry, output, flags):
    command = ["scripts/compile_gate.sh", "crystal", "build"]
    source = None
    if entry in (SUITE, DATA):
        command.append(entry)
    else:
        # Mirror Crystal's spec command: one virtual file named "spec"
        # requires the selected examples. Keep its compiler cache across
        # changes of language without writing a generated file in the repo.
        paths = [entry]
        if Path(entry).is_dir():
            paths = [DATA, *sorted(str(p) for p in Path(entry).rglob("*_spec.cr"))]
        lines = []
        for path in paths:
            literal = json.dumps("./" + path, ensure_ascii=False).replace("#{", r"\#{")
            lines.append("require " + literal)
        source = "\n".join(lines).encode()
        command.extend(["--stdin-filename", str(Path("spec").absolute())])
    return subprocess.run([*command, "-o", output, *flags], input=source).returncode


def build_locked(entry, binary, flags, cache):
    key = fingerprint(entry, flags)
    cache.seek(0)
    if key and os.getenv("NOIR_REBUILD_SPECS") != "1" and cache.read() == stamp(binary, key):
        print(f"{binary} is up to date", flush=True)
        return 0

    # Keep the previous binary usable until the replacement is complete.
    with TemporaryDirectory(dir="bin") as tmp:
        output = Path(tmp) / binary.name
        status = compile_specs(entry, output, flags)
        if status:
            return status
        if key and key != fingerprint(entry, flags):
            sys.exit("Spec inputs changed during compilation. Run the recipe again.")
        output.replace(binary)
    cache.truncate(0)
    if key:
        cache.write(stamp(binary, key))
    return 0


def build(flags):
    run = flags[:1] == ["--run"]
    entry, binary = SUITE, Path("bin/noir_spec")
    if flags[:1] == ["--data-only"]:
        entry, binary = DATA, Path("bin/noir_data_spec")
        flags = flags[1:]
    elif run:
        if len(flags) < 2:
            sys.exit("--run requires a tester or language directory")
        target = Path(flags[1])
        flags = flags[2:]
        # Never cache a compiled entry outside the fingerprinted tester tree.
        if TESTERS not in target.parents or ".." in target.parts:
            sys.exit(f"Expected a tester under {TESTERS}: {target}")
        language = target.is_dir()
        if not language and not (target.is_file() and target.name.endswith(("_spec.cr", "_spec.yml"))):
            sys.exit(f"Unknown tester: {target}")
        yaml = not language and target.suffix == ".yml"
        if language or yaml:
            os.environ["NOIR_SPEC_DATA_PATH"] = str(target)
        if yaml or (language and not any(target.rglob("*_spec.cr"))):
            entry, binary = DATA, Path("bin/noir_data_spec")
        else:
            entry, binary = str(target), Path("bin/noir_focused_spec")

    # One slot for the last handwritten tester or language keeps disk use
    # bounded. Exec under the lock so another scope cannot swap in its
    # binary between validation and launch. Python closes the lock on exec.
    # Stamps contain only ASCII. A damaged record is a cache miss.
    with binary.with_suffix(".stamp").open("a+", encoding="ascii", errors="replace") as cache:
        fcntl.flock(cache, fcntl.LOCK_EX)
        status = build_locked(entry, binary, flags, cache)
        if run and not status:
            cache.flush()
            os.execv(binary, [str(binary)])
        return status


if __name__ == "__main__":
    sys.exit(build(sys.argv[1:]))
