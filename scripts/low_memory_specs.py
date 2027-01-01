"""Build the CLI and run complementary suites on memory-constrained Linux hosts."""

from collections import defaultdict
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory

from build_specs import SUITE, app_inputs, fingerprint, stamp

GATE = ["scripts/compile_gate.sh", "crystal"]
PARTS = ("cli", "runner", "core")
# The largest front end needs the machine to itself. Launch it before CLI tests.
STAGED_PARTS = ("runner", "components", "core")
COMPILER = Path("bin/noir_spec_compiler")
COMPILER_SOURCE = Path("scripts/spec_compiler.cr")
APP_SOURCE = Path("src/noir.cr")
APP = Path("bin/noir")
CLI_SPECS = {"spec/unit_test/cli/binary_surface_spec.cr",
             "spec/unit_test/cli/ai_fake_provider_spec.cr"}
# These specs import the registry but don't run the full analyzer pipeline.
COMPONENT_SPECS = {f"spec/unit_test/{name}_spec.cr" for name in (
    "analyzer/analyzers/javascript/express_unread_prefix",
    "analyzer/elixir_phoenix_forward", "analyzer/mcp_endpoint_support",
    "cli/catalog", "cli/diff_command", "cli/inspect", "cli/router", "cli/tui_command",
    "ai_context/transitive_sinks", "compare/inputs", "output_builder/message_consumer",
    "policy/document", "policy/evaluator", "tagger/framework_taggers/express_auth_resolution",
)}
FLAGS = ["--no-debug", "--link-flags=-Wl,--no-export-dynamic"]
# Include the overlay edits in the compiler cache key. A try block would
# mutate a copy of the struct when removing one of its first two entries.
BINDING_EDITS = (
    (": SmallNodeList = SmallNodeList.new", ": CompactNodeList = CompactNodeList.new", 2),
    ("@observers.try &.reject!", "@observers.reject!", 1),
)
EDGE = re.compile(r'^\s*("(?:[^"\\]|\\.)*") -> ("(?:[^"\\]|\\.)*")')


def partition(units, graph, staged=False):
    # Ask Crystal which files pull in the full registry, including transitively
    # through CLI helpers. Verbose DOT preserves edges to already loaded files.
    component_roots = {p for p in units if p.startswith("spec/unit_test/analyzer/")}
    parents = defaultdict(set)
    for line in graph.splitlines():
        match = EDGE.match(line)
        if match:
            parent, child = map(json.loads, match.groups())
            parents[child].add(parent)
            # Compile concrete analyzers and optimizers with their direct
            # consumers. Shared helpers can pull these in transitively.
            if staged and parent in units and child.startswith(("src/analyzer/analyzers/", "src/optimizer/")):
                component_roots.add(parent)
            # A spec requiring another spec must stay in the same binary.
            if child in units:
                if parent in units:
                    parents[parent].add(child)
                elif parent != SUITE:
                    sys.exit(f"{parent} loads a unit spec across groups. Use ruto test.")

    registry = "src/analyzer/analyzer.cr"
    if registry not in parents:
        sys.exit("Crystal did not report the analyzer registry in the suite dependencies")

    def connected(roots):
        pending = list(roots)
        seen = set()
        while pending:
            node = pending.pop()
            if node not in seen:
                seen.add(node)
                pending.extend(parents[node])
        return units & seen

    # FileAnalyzer discovers concrete hooks via subclasses in the full build.
    runner = connected([registry, "spec/unit_test/models/analyzer_spec.cr"])
    components = connected(component_roots) - runner
    cli = connected(units & CLI_SPECS) - runner - components
    core = units - cli - runner - components
    if staged:
        # Reuse the component build for CLI specs. Move a registry user
        # only when it doesn't share a spec file with the rest of the suite.
        helpers = (runner & COMPONENT_SPECS) - connected(units - COMPONENT_SPECS)
        return {"runner": runner - helpers, "components": components | cli | helpers, "core": core}
    return {"cli": cli, "runner": runner | components, "core": core}


def sources(staged, units):
    graph = subprocess.check_output(
        [*GATE, "tool", "dependencies", "--format", "dot", "--verbose", SUITE], text=True)
    if units is None:
        units = {str(path) for path in Path("spec/unit_test").rglob("*.cr")}
    return partition(units, graph, staged)


def compiler_path(tmp, search_path):
    # Only the helper uses the smaller node lists. Crystal loads bindings.cr
    # relative to its other compiler sources, so build from a private copy.
    bindings = Path("compiler/crystal/semantic/bindings.cr")
    root = next((Path(path) for path in search_path.split(os.pathsep)
                 if (Path(path) / bindings).is_file()), None)
    if root is None or not (root / "VERSION").is_file():
        sys.exit("Staged builds need Crystal compiler sources and VERSION")
    source = (root / bindings).read_text()
    for original, replacement, count in BINDING_EDITS:
        source = source.replace(original, replacement)
        if source.count(replacement) != count:
            sys.exit("Unsupported Crystal binding layout for staged builds")
    overlay = Path(tmp).absolute() / "stdlib"
    shutil.copytree(root / "compiler/crystal", overlay / "compiler/crystal")
    shutil.copyfile(root / "VERSION", overlay / "VERSION")
    (overlay / bindings).write_text(source)
    return os.pathsep.join((str(overlay), search_path))


def ensure_compiler(tmp):
    # Compile the driver once per Crystal toolchain. Suite edits must not
    # invalidate it. The caller holds the same lock used for the staged suites.
    # Bound this even on hosts where Crystal sees more than four CPUs.
    flags = ["-O1", "-Dwithout_interpreter", "-Dwithout_mt", "--threads", "4", *FLAGS]
    toolchain = dict(LLVM_CONFIG="llvm-config-19", LLVM_TARGETS="X86",
                     LLVM_VERSION="19.1.0", LLVM_LDFLAGS="-lLLVM-19")
    # Limit the allocator change to LLVM in this helper. Never pass it
    # to the binaries being built or require a new package.
    cc = shlex.split(os.environ.get("CC", "cc"))
    allocator = subprocess.check_output([*cc, "-print-file-name=libjemalloc.so.2"], text=True).strip()
    if Path(allocator).is_file():
        toolchain["LLVM_LDFLAGS"] = "-Wl,--no-as-needed -l:libjemalloc.so.2 -Wl,--as-needed -lLLVM-19"
    compiler_inputs = [flags, toolchain, BINDING_EDITS]
    key = fingerprint(str(COMPILER_SOURCE), compiler_inputs, paths=[COMPILER_SOURCE])
    record = COMPILER.with_suffix(".stamp")
    if key and record.is_file() and record.read_text(errors="replace") == stamp(COMPILER, key):
        return
    version = subprocess.check_output(["crystal", "env", "CRYSTAL_VERSION"], text=True).strip()
    if not version.startswith("1.22.") or os.uname().machine != "x86_64":
        sys.exit("Staged builds need Crystal 1.22 on x86-64 Linux")
    # The compiler libraries need the native LLVM shared library. Use the
    # LLVM 19 ABI directly so libLLVM is sufficient without llvm-config.
    llvm = subprocess.check_output([*cc, "-print-file-name=libLLVM-19.so"], text=True).strip()
    if not Path(llvm).is_file():
        sys.exit("Install libLLVM-19.so (Debian libllvm19) to build the staged compiler")
    env = dict(os.environ, **toolchain)
    for path in ("PATH", "LIBRARY_PATH"):
        env["CRYSTAL_CONFIG_" + path] = subprocess.check_output(
            ["crystal", "env", "CRYSTAL_" + path], text=True).strip()
    env["CRYSTAL_PATH"] = compiler_path(tmp, env["CRYSTAL_CONFIG_PATH"])
    env.setdefault("GC_MARKERS", "1")
    env.setdefault("GC_FREE_SPACE_DIVISOR", "8")
    print("Building spec compiler (requires libLLVM-19)", flush=True)
    output = Path(tmp) / COMPILER.name
    subprocess.run([*GATE, "build", COMPILER_SOURCE, *flags, "-o", output], check=True, env=env)
    if key and key != fingerprint(str(COMPILER_SOURCE), compiler_inputs, paths=[COMPILER_SOURCE]):
        sys.exit("Compiler inputs changed during compilation. Run the recipe again.")
    output.replace(COMPILER)
    record.write_text(stamp(COMPILER, key) if key else "")


def compile_env(name, staged):
    env = os.environ.copy()
    # The staged spec front end runs on one thread. Let a second marker help
    # trace the typed program before the native workers start.
    env.setdefault("GC_MARKERS", "2" if staged and name != "app" else "1")
    if staged:
        env.setdefault("MALLOC_CONF", "dirty_decay_ms:100,muzzy_decay_ms:0")
        # Keep the unoptimized macro executables out of the regular Crystal cache.
        cache = subprocess.check_output(["crystal", "env", "CRYSTAL_CACHE_DIR"], text=True).strip()
        env["CRYSTAL_CACHE_DIR"] = str(Path(cache) / "noir-compact")
    # The standalone CLI group is small enough to use the default heap.
    if name != "cli":
        env.setdefault("GC_INITIAL_HEAP_SIZE", "2G")
    # Collect more frequently for the group with the largest compiler heap.
    if name == "runner":
        divisor = "24" if staged else "32"
    elif name == "app":
        divisor = "14"
    else:
        divisor = "6" if staged else "4"
    env.setdefault("GC_FREE_SPACE_DIVISOR", divisor)
    return env


def app_key():
    # Test edits cannot affect the CLI. Include both parts of the build driver.
    paths = [Path(__file__), COMPILER_SOURCE, *app_inputs()]
    return fingerprint(str(APP_SOURCE), [], paths=paths)


def build_app(tmp):
    key = app_key()
    record = Path("bin/noir_staged_app.stamp")
    current = stamp(APP, key)
    if key and current and record.is_file() and record.read_text(errors="replace") == current:
        # CLI specs use timestamps to skip stale binaries. A checkout can
        # refresh source mtimes without changing any of the hashed inputs.
        built = APP.stat().st_mtime_ns
        if any(path.stat().st_mtime_ns > built for path in Path("src").rglob("*.cr")):
            os.utime(APP)
            record.write_text(stamp(APP, key))
        print(f"{APP} is up to date", flush=True)
        return
    ensure_compiler(tmp)
    print(f"Building {APP}", flush=True)
    output = Path(tmp) / APP.name
    with APP_SOURCE.open("rb") as source:
        subprocess.run([GATE[0], COMPILER, APP_SOURCE.absolute(), output],
                       stdin=source, env=compile_env("app", True), check=True)
    if key and app_key() != key:
        sys.exit("Application inputs changed during compilation. Run the recipe again.")
    output.replace(APP)
    record.write_text(stamp(APP, key) if key else "")


def compile_part(name, files, output, staged):
    lines = ['require "spec"']
    for path in sorted(files):
        literal = json.dumps("./" + path.removeprefix("spec/"), ensure_ascii=False)
        lines.append("require " + literal.replace("#{", r"\#{"))
    if name == "runner":
        lines.extend(['require "./functional_test/data_testers_spec"',
                      'require "./functional_test/testers/**"'])
    source = ("\n".join(lines) + "\n").encode()
    entry = Path("spec").absolute() / f"{name}_suite.cr"
    env = compile_env(name, staged)
    print(f"Building {name} ({len(files)} unit files)", flush=True)
    if staged:
        command = [GATE[0], COMPILER, entry, output]
    else:
        command = [*GATE, "build", "--stdin-filename", entry, "--single-module", *FLAGS, "-o", output]
    subprocess.run(command, input=source, env=env, check=True)
    if staged:
        # The working directory is private to this build.
        for path in output.parent.glob(f"{output.name}.*"):
            path.unlink()


class SuiteInputs:
    """Read shared sources once, before Crystal tells us which units belong together."""

    def __init__(self):
        self.units = {}
        driver = hashlib.sha256(Path(__file__).read_bytes()).hexdigest()
        self.shared = fingerprint(SUITE, [driver], unit_digests=self.units)
        self.key = self.group_key("all", self.units)

    def group_key(self, name, files):
        if not self.shared:
            return None
        digest = hashlib.sha256(f"{self.shared} {name}\0".encode())
        for path in sorted(files):
            digest.update(os.fsencode(path) + b"\0")
            digest.update(self.units[path])
        return digest.hexdigest()


def read_cache(cache):
    cache.seek(0)
    try:
        data = json.load(cache)
    except ValueError:
        return {}
    return data if isinstance(data, dict) else {}


def write_cache(cache, data):
    cache.seek(0)
    cache.truncate()
    json.dump(data, cache)
    cache.flush()


def run(staged=False, app=False):
    if sys.platform != "linux" or sys.version_info < (3, 9):
        sys.exit("test-low-memory requires Linux and Python 3.9 or newer")
    if not app and os.environ.get("NOIR_SPEC_JOBS", "2") not in ("1", "2"):
        sys.exit("NOIR_SPEC_JOBS must be 1 or 2")
    serial = os.environ.get("NOIR_SPEC_JOBS") == "1"
    if staged and os.getenv("CRYSTAL_OPTS"):
        sys.exit("Staged builds do not support CRYSTAL_OPTS")
    prefix = "bin/noir_staged" if staged else "bin/noir"
    binaries = {name: Path(f"{prefix}_{name}_spec") for name in (STAGED_PARTS if staged else PARTS)}
    env = os.environ.copy()
    env.setdefault("GC_MARKERS", "2")
    failed = False
    with TemporaryDirectory(dir="bin") as tmp, open(f"{prefix}_parts.stamp", "a+") as cache:
        fcntl.flock(cache, fcntl.LOCK_EX)
        # The app and staged suites share a compiler and its cache lock.
        if app:
            return build_app(tmp)
        snapshot = SuiteInputs()
        key = snapshot.key
        saved = read_cache(cache) if key and os.getenv("NOIR_REBUILD_SPECS") != "1" else {}
        stamps = {name: stamp(binary, key) for name, binary in binaries.items()}
        # Avoid asking Crystal for dependencies on an unchanged checkout.
        if all(stamps.values()) and saved.get("outputs") == stamps:
            groups = None
            print("All spec binaries are up to date", flush=True)
        else:
            groups = sources(staged, set(snapshot.units) if key else None)
        compiler_ready = False

        # The CLI examples spend most of their time waiting for subprocesses.
        # Start them early. Only tests overlap with the next compile.
        # Keep at most two suites running, including on a binary cache hit.
        children = []
        try:
            for name, binary in binaries.items():
                # A partial cache hit can launch both earlier groups right
                # away. Reserve a slot before compiling the next binary too.
                if len(children) >= 2:
                    children[-2][1].wait()
                if groups is not None:
                    files = groups[name]
                    part_key = snapshot.group_key(name, files)
                    current = stamp(binary, part_key)
                    if not part_key or not current or saved.get(name) != current:
                        if staged and not compiler_ready:
                            ensure_compiler(tmp)
                            compiler_ready = True
                        output = Path(tmp) / binary.name
                        compile_part(name, files, output, staged)
                        if key and SuiteInputs().key != key:
                            sys.exit("Spec inputs changed during compilation. Run the recipe again.")
                        output.replace(binary)
                        # Keep completed work if a later group fails. Only
                        # publish a full-suite hit once every group is ready.
                        if key:
                            saved.pop("outputs", None)
                            saved[name] = stamp(binary, part_key)
                            stamps[name] = stamp(binary, key)
                            write_cache(cache, saved)
                log = Path(tmp) / f"{name}.log"
                child_env = env
                if staged and name == "core":
                    # This last group never overlaps a compiler. Let its large
                    # parser examples allocate more between collections.
                    child_env = env.copy()
                    child_env.setdefault("GC_FREE_SPACE_DIVISOR", "1")
                with log.open("wb") as stream:
                    child = subprocess.Popen([binary], stdout=stream, stderr=subprocess.STDOUT, env=child_env)
                children.append((name, child, log))
                if serial:
                    child.wait()
            if groups is not None and key:
                # Stamp only the binaries we validated, before any test can
                # replace one while the remaining groups are being built.
                saved["outputs"] = stamps
                write_cache(cache, saved)
        finally:
            for name, child, log in children:
                if child.wait():
                    failed = True
                print(f"--- {name} ---", flush=True)
                with log.open("rb") as stream:
                    shutil.copyfileobj(stream, sys.stdout.buffer)
    return int(failed)


if __name__ == "__main__":
    if sys.argv[1:] not in ([], ["--staged"], ["--app"]):
        sys.exit("Usage: low_memory_specs.py [--staged | --app]")
    try:
        sys.exit(run(staged=len(sys.argv) > 1, app=sys.argv[1:] == ["--app"]))
    except subprocess.CalledProcessError as ex:
        sys.exit(ex.returncode)
