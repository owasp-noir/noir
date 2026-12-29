"""Integration tests for the low-memory recipe with a stand-in compiler."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest


@unittest.skipUnless(sys.platform == "linux" and sys.version_info >= (3, 9),
                     "Linux low-memory suite")
class LowMemorySpecsTest(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.env = dict(os.environ, PATH=f"{self.root}:{os.environ['PATH']}",
                        NOIR_COMPILE_SLOTS="0", NOIR_REBUILD_SPECS="0",
                        CRYSTAL_PATH="", CRYSTAL_OPTS="", NOIR_SPEC_JOBS="2")
        for key in ("GC_MARKERS", "GC_FREE_SPACE_DIVISOR", "GC_INITIAL_HEAP_SIZE"):
            self.env.pop(key, None)
        scripts = Path(__file__).resolve().parents[1]
        for subdir in ("bin", "scripts", "src", "spec/unit_test"):
            (self.root / subdir).mkdir(parents=True)
        for name in ("build_specs.py", "low_memory_specs.py", "compile_gate.sh", "spec_compiler.cr"):
            shutil.copy(scripts / name, self.root / "scripts" / name)
        for name in ("shard.yml", "shard.lock", "spec/suite.cr"):
            (self.root / name).touch()
        for name in ("cli/binary_surface", "models/analyzer", "analyzer/one",
                     "analyzer/specification/two", "plain", "shared", "caller"):
            path = self.root / f"spec/unit_test/{name}_spec.cr"
            path.parent.mkdir(parents=True, exist_ok=True)
            path.touch()
        (self.root / "src/noir.cr").write_text('puts "hello"')
        self.bindings = self.root / "stdlib/compiler/crystal/semantic/bindings.cr"
        self.bindings.parent.mkdir(parents=True)
        self.bindings.write_text(": SmallNodeList = SmallNodeList.new\n" * 2
                                 + "@observers.try &.reject! &.same?(observer)\n")
        (self.root / "stdlib/VERSION").write_text("1.22.0")
        cc = self.root / "cc"
        cc.write_text("""#!/bin/sh
if [ "$1" = "-print-file-name=libjemalloc.so.2" ]; then
    echo "${TEST_ALLOCATOR:-libjemalloc.so.2}"
else
    echo scripts/spec_compiler.cr
fi
""")
        cc.chmod(0o755)
        self.env["CC"] = "cc"
        compiler = self.root / "crystal"
        compiler.write_text(f"#!{sys.executable}\n" + r'''
from pathlib import Path
import os
import sys

args = sys.argv[1:]
if args == ["--version"]:
    with open("versions", "a") as log:
        print("version", file=log)
    print("1.22")
elif args[0] == "env":
    print("1.22.0" if args[1] == "CRYSTAL_VERSION" else "lib:stdlib")
elif args[0] == "build" and "scripts/spec_compiler.cr" in args:
    overlay = Path(os.environ["CRYSTAL_PATH"].split(":")[0])
    assert (overlay / "VERSION").read_text() == "1.22.0"
    bindings = overlay / "compiler/crystal/semantic/bindings.cr"
    assert bindings.read_text().count("CompactNodeList.new") == 2
    assert "@observers.reject! &.same?(observer)" in bindings.read_text()
    assert os.environ["CRYSTAL_CONFIG_PATH"] == "lib:stdlib"
    assert "-O1" in args and "-Dwithout_interpreter" in args
    assert "--single-module" not in args and args[args.index("--threads")+1] == "4"
    assert "--no-debug" in args and "--link-flags=-Wl,--no-export-dynamic" in args
    assert "-Dwithout_mt" in args
    assert "-lLLVM-19" in os.environ["LLVM_LDFLAGS"]
    assert ("libjemalloc.so.2" in os.environ["LLVM_LDFLAGS"]) == bool(os.getenv("TEST_ALLOCATOR"))
    output = Path(args[args.index("-o")+1])
    output.write_bytes(Path(sys.argv[0]).read_bytes())
    output.chmod(0o755)
    with open("compilers", "a") as log:
        print("compiled", file=log)
elif args[0] == "tool":
    assert "--verbose" in args
    if os.environ.get("DIRECT_ANALYZER"):
        print('  "spec/unit_test/tagger/auth_spec.cr" -> "src/analyzer/analyzers/javascript/express.cr"')
        print('  "spec/unit_test/optimizer_spec.cr" -> "src/optimizer/optimizer.cr"')
        print('  "spec/unit_test/tagger/auth_spec.cr" -> "spec/unit_test/helper_spec.cr"')
        print('  "spec/unit_test/shared_spec.cr" -> "src/analyzer/analyzers/javascript/express.cr"')
        print('  "spec/unit_test/plain_spec.cr" -> "src/util.cr"')
        print('  "src/util.cr" -> "src/analyzer/analyzers/javascript/express.cr"')
    if os.environ.get("HELPERS"):
        print('  "spec/unit_test/cli/inspect_spec.cr" -> "src/shared.cr"')
        print('  "spec/unit_test/cli/router_spec.cr" -> "src/shared.cr"')
        print('  "spec/unit_test/caller_spec.cr" -> "spec/unit_test/cli/router_spec.cr"')
    if os.environ.get("CROSS_GROUP"):
        print('  "spec/support/one.cr" -> "spec/unit_test/plain_spec.cr"')
    if os.environ.get("BAD_GRAPH"):
        sys.exit(0)
    print('  "spec/unit_test/caller_spec.cr" -> "src/shared.cr"')
    print('  "src/shared.cr" -> "src/analyzer/analyzer.cr" [label="duplicate skipped"]')
    print('  "spec/unit_test/caller_spec.cr" -> "spec/unit_test/shared_spec.cr"')
else:
    if Path(sys.argv[0]).name == "noir_spec_compiler":
        if args[0].endswith("/src/noir.cr"):
            assert len(args) == 2 and Path(args[0]).read_bytes() == sys.stdin.buffer.read()
            assert os.environ["GC_FREE_SPACE_DIVISOR"] == "14"
            assert os.environ["GC_MARKERS"] == "1"
            output = Path(args[1])
            output.write_text("new binary")
            output.chmod(0o755)
            with open("builds", "a") as log:
                print("app", file=log)
            if os.getenv("EDIT_DURING_BUILD"):
                Path("src/noir.cr").write_text("# edited")
            sys.exit(1 if os.getenv("FAIL_BUILD") else 0)
        assert args[0].endswith("_suite.cr")
        output = Path(args[1])
        assert len(args) == 2
        assert not list(output.parent.glob("*.bc"))
        Path(str(output) + ".0.bc").touch()
        Path(str(output) + ".0.o").touch()
    else:
        assert args[0] == "build" and "--single-module" in args
        output = Path(args[args.index("-o")+1])
    group = output.name.split("_")[-2]
    if group == "core" and os.getenv("CHECK_OVERLAP"):
        assert Path("first_done").exists(), "third build overlapped both test groups"
    with open("builds", "a") as log:
        print(group, os.environ["GC_MARKERS"], os.environ["GC_FREE_SPACE_DIVISOR"], file=log)
    with open("heaps", "a") as log:
        print(os.getenv("GC_INITIAL_HEAP_SIZE", "default"), file=log)
    if group == os.environ.get("EDIT_DURING_BUILD"):
        Path("spec/unit_test/plain_spec.cr").write_text("# modified")
    if group == os.environ.get("FAIL_BUILD"):
        sys.exit(1)
    Path(group + ".cr").write_bytes(sys.stdin.buffer.read())
    output.write_text(f"""#!/bin/sh
if [ "$CHECK_OVERLAP" = "{group}" ]; then
    sleep 0.5
    touch first_done
fi
echo "$GC_FREE_SPACE_DIVISOR" > {group}.gc
echo {group} >> runs
if [ "$REPLACE_DURING_RUN" = "{group}" ]; then
    cp "$0" "$0.new"
    mv "$0.new" "$0"
fi
[ "$FAIL_RUN" != "{group}" ]
""")
    output.chmod(0o755)
''')
        compiler.chmod(0o755)

    def execute(self, success=True, staged=False, app=False, **kwargs):
        cmd = [sys.executable, "scripts/low_memory_specs.py"]
        if app:
            cmd.append("--app")
        elif staged:
            cmd.append("--staged")
        result = subprocess.run(cmd,
                                cwd=self.root, env=dict(self.env, **kwargs),
                                text=True, capture_output=True)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)

    def lines(self, name):
        return (self.root / name).read_text().splitlines()

    def test_partitions_cover_every_file_once_and_preserve_hooks(self):
        self.execute()
        self.assertEqual(self.lines("builds"), ["cli 1 4", "runner 1 32", "core 1 4"])
        self.assertEqual(self.lines("heaps"), ["default", "2G", "2G"])
        self.assertEqual(self.lines("core.gc"), [""])
        groups = {key: self.lines(key + ".cr") for key in ("cli", "runner", "core")}
        self.assertIn('require "./unit_test/cli/binary_surface_spec.cr"', groups["cli"])
        self.assertIn('require "./unit_test/analyzer/specification/two_spec.cr"', groups["runner"])
        self.assertIn('require "./unit_test/plain_spec.cr"', groups["core"])
        for name in ("analyzer/one", "models/analyzer", "shared", "caller"):
            self.assertIn(f'require "./unit_test/{name}_spec.cr"', groups["runner"])
        self.assertIn('require "./functional_test/testers/**"', groups["runner"])
        self.assertIn('require "./functional_test/data_testers_spec"', groups["runner"])
        units = [s for lines in groups.values() for s in lines if "./unit_test/" in s]
        self.assertEqual(len(set(units)), 7)
        self.assertEqual(len(units), 7)

    @unittest.skipUnless(sys.platform == "linux" and os.uname().machine == "x86_64", "staged builds need x86-64")
    def test_staged_compiler_and_components_are_cached_separately(self):
        self.execute(staged=True)
        self.assertEqual(self.lines("builds"), ["runner 2 24", "components 2 6", "core 2 6"])
        self.assertEqual(self.lines("runner.gc"), [""])
        self.assertEqual(self.lines("components.gc"), [""])
        self.assertEqual(self.lines("core.gc"), ["1"])
        self.assertIn('require "./unit_test/models/analyzer_spec.cr"', self.lines("runner.cr"))
        self.assertIn('require "./unit_test/cli/binary_surface_spec.cr"', self.lines("components.cr"))
        self.assertIn('require "./unit_test/analyzer/one_spec.cr"', self.lines("components.cr"))
        self.assertNotIn('require "./unit_test/analyzer/one_spec.cr"', self.lines("runner.cr"))
        (self.root / "spec/unit_test/analyzer/one_spec.cr").write_text("# edited")
        self.execute(staged=True)
        self.assertEqual(self.lines("builds")[3:], ["components 2 6"])
        self.assertEqual(self.lines("compilers"), ["compiled"])
        self.execute()
        self.execute(staged=True, BAD_GRAPH="1")
        self.assertEqual(len(self.lines("builds")), 7)
        (self.root / "scripts/spec_compiler.cr").write_text("# changed driver")
        self.execute(staged=True)
        self.assertEqual(len(self.lines("compilers")), 2)
        self.assertEqual(self.lines("builds")[7:], self.lines("builds")[:3])
        self.execute(False, staged=True, CRYSTAL_OPTS="--debug")

    @unittest.skipUnless(sys.platform == "linux" and os.uname().machine == "x86_64", "staged builds need x86-64")
    def test_staged_components_include_direct_imports_and_linked_specs(self):
        units = self.root / "spec/unit_test"
        (units / "tagger").mkdir()
        (units / "tagger/auth_spec.cr").touch()
        (units / "helper_spec.cr").touch()
        (units / "optimizer_spec.cr").touch()
        for staged in (False, True):
            self.execute(staged=staged, DIRECT_ANALYZER="1")
            target = "components" if staged else "core"
            groups = ("runner", "core", "components" if staged else "cli")
            expected = {"tagger/auth": target, "helper": target, "optimizer": target,
                        "plain": "core", "shared": "runner"}
            for name, group in expected.items():
                line = f'require "./unit_test/{name}_spec.cr"'
                self.assertEqual([g for g in groups if line in self.lines(g + ".cr")], [group], name)

    @unittest.skipUnless(sys.platform == "linux" and os.uname().machine == "x86_64", "staged builds need x86-64")
    def test_staged_components_only_move_independent_helpers(self):
        for name in ("inspect", "router"):
            (self.root / f"spec/unit_test/cli/{name}_spec.cr").touch()
        self.execute(staged=True, HELPERS="1")
        self.assertEqual(self.lines("heaps"), ["2G"] * 3)
        for name, group in (("inspect", "components"), ("router", "runner")):
            line = f'require "./unit_test/cli/{name}_spec.cr"'
            self.assertIn(line, self.lines(group + ".cr"))
            self.assertNotIn(line, self.lines("components.cr" if group == "runner" else "runner.cr"))
        (self.root / "spec/unit_test/cli/inspect_spec.cr").write_text("# edited")
        self.execute(staged=True, HELPERS="1")
        self.assertEqual(self.lines("builds")[3:], ["components 2 6"])
        self.execute(staged=True, HELPERS="1", NOIR_REBUILD_SPECS="1",
                     GC_INITIAL_HEAP_SIZE="256M", GC_FREE_SPACE_DIVISOR="12", GC_MARKERS="3")
        self.assertEqual(self.lines("core.gc"), ["12"])
        self.assertEqual(self.lines("heaps")[-3:], ["256M"] * 3)
        self.assertEqual(self.lines("builds")[-3:], [g + " 3 12" for g in ("runner", "components", "core")])

    @unittest.skipUnless(sys.platform == "linux" and os.uname().machine == "x86_64", "staged builds need x86-64")
    def test_compact_app_shares_driver_but_not_test_inputs(self):
        self.execute(app=True)
        source = self.root / "src/noir.cr"
        source.touch()
        self.execute(app=True)
        self.assertGreaterEqual((self.root / "bin/noir").stat().st_mtime_ns, source.stat().st_mtime_ns)
        self.execute(staged=True)
        (self.root / "spec/unit_test/plain_spec.cr").write_text("# test edit")
        self.execute(app=True)
        self.assertEqual(self.lines("compilers"), ["compiled"])
        self.assertEqual(self.lines("builds").count("app"), 1)
        (self.root / "src/new.cr").touch()
        self.execute(app=True)
        self.assertEqual(self.lines("builds").count("app"), 2)
        self.assertEqual(self.lines("compilers"), ["compiled"])
        (self.root / "bin/noir").write_text("external build")
        self.execute(False, app=True, FAIL_BUILD="1")
        self.execute(False, app=True, EDIT_DURING_BUILD="1")
        self.assertEqual((self.root / "bin/noir").read_text(), "external build")
        self.execute(app=True, TEST_ALLOCATOR="scripts/spec_compiler.cr")
        self.assertEqual(self.lines("compilers"), ["compiled", "compiled"])
        self.assertEqual((self.root / "bin/noir").read_text(), "new binary")
        self.execute(False, app=True, CRYSTAL_OPTS="--debug")

    @unittest.skipUnless(sys.platform == "linux" and os.uname().machine == "x86_64", "staged builds need x86-64")
    def test_compiler_overlay_is_private_and_rejects_unknown_layouts(self):
        original = self.bindings.read_text()
        self.execute(app=True)
        self.assertEqual(self.bindings.read_text(), original)
        self.bindings.write_text(original.replace("reject!", "delete"))
        (self.root / "scripts/spec_compiler.cr").write_text("# changed helper")
        self.execute(False, staged=True)
        self.bindings.write_text("# different Crystal layout")
        (self.root / "scripts/spec_compiler.cr").write_text("# new helper")
        self.execute(False, staged=True)
        self.assertEqual(self.lines("compilers"), ["compiled"])
        self.assertEqual(self.lines("builds"), ["app"])

    @unittest.skipUnless(sys.platform == "linux" and os.uname().machine == "x86_64", "staged builds need x86-64")
    def test_damaged_compact_stamps_do_not_block_rebuilding(self):
        self.execute(app=True)
        for name in ("noir_staged_app", "noir_spec_compiler"):
            (self.root / f"bin/{name}.stamp").write_bytes(b"\xff")
        self.execute(app=True)
        self.execute(app=True)
        self.assertEqual(self.lines("compilers"), ["compiled"] * 2)
        self.assertEqual(self.lines("builds"), ["app"] * 2)

    def test_reuse_and_failure_propagation(self):
        self.execute()
        self.execute(False, FAIL_RUN="runner", NOIR_SPEC_JOBS="1")
        self.assertEqual(len(self.lines("builds")), 3)
        self.assertCountEqual(self.lines("runs"), ["cli", "runner", "core"] * 2)
        (self.root / "spec/unit_test/analyzer/new_spec.cr").touch()
        self.execute(False, FAIL_BUILD="runner")
        self.assertEqual(self.lines("runs")[6:], ["cli"])
        self.assertEqual(self.lines("builds")[3:], ["runner 1 32"])
        self.execute(GC_MARKERS="3", GC_FREE_SPACE_DIVISOR="12")
        self.assertEqual(self.lines("builds")[4:], ["runner 3 12"])
        self.execute(NOIR_REBUILD_SPECS="1", GC_MARKERS="3", GC_FREE_SPACE_DIVISOR="12",
                     GC_INITIAL_HEAP_SIZE="256M")
        self.assertEqual(self.lines("heaps")[-3:], ["256M"] * 3)
        self.assertEqual(self.lines("builds")[-3:], ["cli 3 12", "runner 3 12", "core 3 12"])

    def test_partial_cache_hit_waits_for_first_group_before_building_core(self):
        self.execute()
        (self.root / "spec/unit_test/plain_spec.cr").write_text("# change")
        self.execute(CHECK_OVERLAP="cli")
        self.assertEqual(self.lines("builds")[3:], ["core 1 4"])

    def test_only_affected_groups_rebuild_after_unit_edits(self):
        self.execute()
        self.execute(BAD_GRAPH="1")  # A full cache hit does not ask Crystal for the graph.
        (self.root / "spec/unit_test/plain_spec.cr").write_text("# change")
        self.execute()
        self.assertEqual(self.lines("builds")[3:], ["core 1 4"])
        (self.root / "spec/unit_test/cli/binary_surface_spec.cr").rename(
            self.root / "spec/unit_test/moved_spec.cr")
        self.execute()
        self.assertEqual(self.lines("builds")[4:], ["cli 1 4", "core 1 4"])
        (self.root / "spec/spec_helper.cr").touch()
        self.execute()
        self.assertEqual(self.lines("builds")[6:], self.lines("builds")[:3])
        self.assertCountEqual(self.lines("runs"), ["cli", "runner", "core"] * 5)

    def test_one_input_pass_plus_one_validation_per_compile(self):
        self.execute()
        self.assertEqual(len(self.lines("versions")), 4)
        self.execute()
        self.assertEqual(len(self.lines("versions")), 5)
        (self.root / "spec/unit_test/plain_spec.cr").write_text("# change")
        self.execute()
        self.assertEqual(len(self.lines("versions")), 7)
        self.assertEqual(self.lines("builds")[3:], ["core 1 4"])

    def test_completed_groups_survive_a_later_compiler_failure(self):
        self.execute(False, FAIL_BUILD="core")
        self.execute()
        self.assertEqual(self.lines("builds"), ["cli 1 4", "runner 1 32", "core 1 4", "core 1 4"])
        self.assertCountEqual(self.lines("runs"), ["cli", "runner"] * 2 + ["core"])
        self.execute(BAD_GRAPH="1")

    def test_retry_revalidates_completed_groups_and_same_size_edits(self):
        unit = self.root / "spec/unit_test/cli/binary_surface_spec.cr"
        unit.write_text("# before")
        modified = unit.stat().st_mtime_ns
        self.execute(False, FAIL_BUILD="core")
        unit.write_text("# edited")
        os.utime(unit, ns=(modified, modified))
        self.execute()
        self.assertEqual(self.lines("builds")[3:], ["cli 1 4", "core 1 4"])

    def test_binary_replaced_while_running_does_not_get_a_clean_stamp(self):
        self.execute(NOIR_SPEC_JOBS="1", REPLACE_DURING_RUN="cli")
        self.execute()
        self.assertEqual(self.lines("builds")[3:], ["cli 1 4"])

    def test_disabled_cache_still_partitions_all_units(self):
        (self.root / "spec/unit_test/alias.cr").symlink_to("plain_spec.cr")
        for _ in range(2):
            self.execute()
            self.assertIn('require "./unit_test/alias.cr"', self.lines("core.cr"))
        self.assertEqual(len(self.lines("builds")), 6)

    def test_mid_build_edit_never_publishes_stale_output(self):
        self.execute(False, EDIT_DURING_BUILD="cli")
        self.assertFalse((self.root / "bin/noir_cli_spec").exists())
        self.assertFalse((self.root / "runs").exists())
        self.execute()
        self.assertCountEqual(self.lines("runs"), ["cli", "runner", "core"])

    def test_replaced_binary_and_invalid_cache_are_not_trusted(self):
        self.execute()
        (self.root / "bin/noir_runner_spec").write_text("#!/bin/sh\nexit 1\n")
        self.execute()
        self.assertEqual(self.lines("builds")[3:], ["runner 1 32"])
        (self.root / "bin/noir_parts.stamp").write_text("{")
        self.execute()
        self.assertEqual(self.lines("builds")[4:], self.lines("builds")[:3])
        self.execute(CRYSTAL_PATH="/custom/path")
        self.assertEqual(self.lines("builds")[7:], self.lines("builds")[:3])

    def test_unrecognized_graph_or_invalid_job_count_never_runs_a_subset(self):
        self.execute(False, BAD_GRAPH="1")
        self.execute(False, CROSS_GROUP="1")
        self.execute(False, NOIR_SPEC_JOBS="0")
        self.assertFalse((self.root / "runs").exists())
