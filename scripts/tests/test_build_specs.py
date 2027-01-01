"""Run with python3 -m unittest discover -s scripts/tests."""

from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest


class SpecBuildTest(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.env = dict(os.environ, PATH=f"{self.root}:{os.environ['PATH']}",
                        NOIR_COMPILE_SLOTS="0", NOIR_REBUILD_SPECS="0", CRYSTAL_PATH="",
                        NOIR_SPEC_DATA_PATH="", NOIR_SPEC_DEBUG="0", CRYSTAL_OPTS="",
                        NOIR_SPEC_JOBS="2")
        self.env.pop("NOIR_SPEC_LOW_MEMORY", None)
        self.env.pop("GC_FREE_SPACE_DIVISOR", None)
        self.env.pop("GC_MARKERS", None)
        self.env.pop("GC_INITIAL_HEAP_SIZE", None)
        self.env.pop("GC_MAXIMUM_HEAP_SIZE", None)
        (self.root / "scripts").mkdir()
        for name in ("Rutofile", "scripts/compile_gate.sh", "scripts/build_specs.py",
                     "scripts/ci_specs.sh", "scripts/compile_specs.sh", "scripts/run_tester.sh"):
            shutil.copy(Path(__file__).resolve().parents[2] / name, self.root / name)
        for name in ("shard.yml", "shard.lock", "spec/suite.cr"):
            self.write(name)
        self.write("crystal", """#!/bin/sh
set -eu
if [ "$1" = --version ]; then echo "${VERSION:-1}"; exit 0; fi
[ "$1" = build ] || exit 2
case "$2" in
  spec/suite.cr|spec/functional_test/data_testers_spec.cr)
    echo "$2" >> builds
    shift 2 ;;
  --stdin-filename)
    [ "$3" = "$PWD/spec" ] || exit 2
    cat > entry
    echo focused >> builds
    shift 3 ;;
  *) exit 2 ;;
esac
[ "$1" = -o ] || exit 2
echo "$@" >> build_args
echo "${GC_FREE_SPACE_DIVISOR:-unset} ${GC_MARKERS:-unset}" >> build_gc
echo "${GC_INITIAL_HEAP_SIZE:-unset} ${GC_MAXIMUM_HEAP_SIZE:-unset}" >> build_heap
cat > "$2" <<'SCRIPT'
#!/bin/sh
echo "${NOIR_SPEC_DATA_PATH:-$*}" >> runs
echo "${GC_INITIAL_HEAP_SIZE:-unset} ${GC_MAXIMUM_HEAP_SIZE:-unset}" >> run_heap
SCRIPT
chmod +x "$2"
case "${ACTION:-}" in
  fail) exit 3 ;;
  edit) echo changed >> spec/suite.cr ;;
  slow) sleep 0.2 ;;
esac
""").chmod(0o755)

    def write(self, name, text=""):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        return path

    def build(self, success=True, recipe="spec-build", args=(), **env):
        result = subprocess.run(["ruto", recipe, "--", *args], cwd=self.root,
                                env={**self.env, **env}, capture_output=True, text=True)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        return len((self.root / "builds").read_text().splitlines())

    def test_only_compiled_inputs_invalidate(self):
        self.assertEqual(self.build(), 1)
        self.write("spec/functional_test/fixtures/app.cr")
        self.write("spec/functional_test/testers/app_spec.yml")
        self.write("src/ext/parser.o")
        self.assertEqual(self.build(), 1)
        for count, name in enumerate(("src/app.cr", "src/catalog.yml", "src/ext/parser.c",
                                      "spec/unit_test/app_spec.cr", "spec/support/data_testers.cr",
                                      "lib/foo/src/foo.cr", "scripts/helper.cr", "shard.lock"), 2):
            self.write(name, "changed")
            self.assertEqual(self.build(), count, name)
        (self.root / "src/app.cr").unlink()
        self.assertEqual(self.build(), count + 1)

    def test_yaml_testers_share_a_runner_separate_from_the_full_suite(self):
        def run(name, **kwargs):
            return self.build(recipe="test-func-one", args=[name], **kwargs)

        first = self.write("spec/functional_test/testers/js/a_spec.yml")
        second = self.write("spec/functional_test/testers/js/b_spec.yml")
        self.assertEqual(self.build(), 1)
        self.assertEqual(run("js/a"), 2)
        self.assertEqual(run("js/b"), 2)
        self.assertEqual(self.build(), 2)
        first.write_text("new expectation")
        self.write("spec/functional_test/fixtures/js/a/app.cr")
        self.write("spec/unit_test/example_spec.cr")
        self.assertEqual(run("js/a"), 2)
        self.write("spec/support/data_testers.cr")
        self.assertEqual(run("js/b", success=False, ACTION="fail"), 3)
        self.assertEqual(run("js/b"), 4)
        self.assertEqual((self.root / "builds").read_text().splitlines(),
                         ["spec/suite.cr"] + ["spec/functional_test/data_testers_spec.cr"] * 3)
        self.assertEqual((self.root / "runs").read_text().splitlines(),
                         [str(path.relative_to(self.root)) for path in (first, second, first, second)])

    def test_focused_crystal_runner_uses_only_the_requested_tester(self):
        def run(tester, **kwargs):
            return self.build(recipe="test-func-one", args=[tester], **kwargs)

        first = self.write("spec/functional_test/testers/js/a_spec.cr")
        self.write("spec/functional_test/testers/js/b_spec.cr")
        self.assertEqual(run("js/a"), 1)
        self.assertEqual((self.root / "entry").read_text(),
                         'require "./spec/functional_test/testers/js/a_spec.cr"')
        self.assertEqual(run("js/a"), 1)
        first.write_text("changed")
        self.assertEqual(run("js/a"), 2)
        self.assertEqual(run("js/b"), 3)
        self.assertEqual(run("js/a"), 4)
        self.assertEqual(run("js/a", NOIR_REBUILD_SPECS="1"), 5)
        self.assertEqual(run("js/missing", success=False), 5)
        self.assertEqual(len((self.root / "runs").read_text().splitlines()), 6)

    def test_focused_runner_rejects_untracked_entries(self):
        self.write("spec/functional_test/testers/js/a_spec.cr")
        self.write("spec/functional_test/fixtures/app_spec.cr")
        self.assertEqual(self.build(recipe="test-func-one", args=["js/a"]), 1)
        self.assertEqual(self.build(False, recipe="test-func-one", args=["../fixtures/app"]), 1)
        self.assertEqual(self.build(False, recipe="test-func-lang", args=["../fixtures"]), 1)
        self.assertEqual(len((self.root / "runs").read_text().splitlines()), 1)

    def test_mixed_language_runner_reloads_yaml_and_tracks_crystal_files(self):
        def run(**kwargs):
            return self.build(recipe="test-func-lang", args=["js"], **kwargs)

        yaml = self.write("spec/functional_test/testers/js/a_spec.yml")
        self.write("spec/functional_test/testers/other/c_spec.cr")
        self.assertEqual(run(), 1)
        self.assertEqual(self.build(recipe="test-func-one", args=["js/a"]), 1)
        tester = self.write("spec/functional_test/testers/js/sub/b_spec.cr")
        self.assertEqual(run(), 2)
        self.assertEqual((self.root / "entry").read_text().splitlines(), [
            'require "./spec/functional_test/data_testers_spec.cr"',
            'require "./spec/functional_test/testers/js/sub/b_spec.cr"',
        ])
        yaml.write_text("new expectations")
        self.write("spec/functional_test/fixtures/js/sub/app.cr")
        self.assertEqual(run(), 2)
        tester.write_text("updated")
        self.assertEqual(run(success=False, ACTION="fail"), 3)
        self.assertEqual(run(), 4)
        tester.unlink()
        self.assertEqual(run(), 4)
        group = "spec/functional_test/testers/js"
        self.assertEqual((self.root / "runs").read_text().splitlines(),
                         [group, group + "/a_spec.yml"] + [group] * 4)

    def test_partial_last_chunk_invalidates_with_same_size_and_mtime(self):
        path = self.write("src/nested/parser.c", "a" * (256 * 1024) + "b")
        self.assertEqual(self.build(), 1)
        modified = path.stat().st_mtime_ns
        with path.open("r+b") as source:
            source.seek(-1, os.SEEK_END)
            source.write(b"c")
        os.utime(path, ns=(modified, modified))
        self.assertEqual(self.build(), 2)
        self.assertEqual(self.build(), 2)

    def test_link_in_filtered_tree_disables_reuse_without_following_it(self):
        root = self.root / "spec/unit_test"
        root.mkdir()
        (root / "cycle").symlink_to(root, target_is_directory=True)
        self.assertEqual(self.build(), 1)
        self.assertEqual(self.build(), 2)

    def test_cache_hit_still_runs_both_test_groups(self):
        for _ in range(2):
            self.assertEqual(self.build(recipe="test"), 1)
        self.assertCountEqual((self.root / "runs").read_text().splitlines(),
                              ["--tag functional", "--tag ~functional"] * 2)

    def test_individual_groups_share_the_suite_and_keep_their_filters(self):
        self.assertEqual(self.build(recipe="test-unit"), 1)
        self.assertEqual(self.build(recipe="test-func"), 1)
        self.write("spec/functional_test/testers/app_spec.yml")
        self.assertEqual(self.build(recipe="test-func"), 1)
        self.write("spec/unit_test/app_spec.cr")
        self.assertEqual(self.build(recipe="test-unit"), 2)
        self.assertEqual(self.build(recipe="spec-build"), 2)
        self.assertEqual((self.root / "runs").read_text().splitlines(),
                         ["--tag ~functional", "--tag functional",
                          "--tag functional", "--tag ~functional"])

    def test_group_does_not_run_the_old_binary_after_a_failed_rebuild(self):
        self.assertEqual(self.build(recipe="test-unit"), 1)
        self.write("spec/support/data_testers.cr")
        self.assertEqual(self.build(False, recipe="test-func", ACTION="fail"), 2)
        self.assertEqual((self.root / "runs").read_text().splitlines(), ["--tag ~functional"])

    def test_suite_debug_flags_invalidate_the_cached_binary(self):
        self.assertEqual(self.build(), 1)
        self.assertEqual(self.build(recipe="test-unit"), 1)
        self.assertEqual(self.build(NOIR_SPEC_DEBUG="1"), 2)
        self.assertEqual(self.build(NOIR_SPEC_DEBUG="1", recipe="test-func"), 2)
        self.assertEqual(self.build(CRYSTAL_OPTS="--debug"), 3)
        self.assertEqual(self.build(), 4)
        builds = (self.root / "build_args").read_text().splitlines()
        self.assertEqual(["--no-debug" in args.split() for args in builds],
                         [True, False, False, True])

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux suite compiler settings")
    def test_suite_memory_flags_and_cache(self):
        self.assertEqual(self.build(), 1)
        self.assertEqual(self.build(recipe="test-func"), 1)
        self.assertEqual(self.build(NOIR_SPEC_LOW_MEMORY="0"), 2)
        self.assertEqual(self.build(CRYSTAL_OPTS="--threads 3"), 3)
        self.assertEqual(self.build(NOIR_SPEC_LOW_MEMORY="1"), 4)
        # Only compiler resource settings change, so the binary stays valid.
        self.assertEqual(self.build(), 4)
        self.assertEqual(self.build(NOIR_SPEC_LOW_MEMORY="1", NOIR_REBUILD_SPECS="1",
                                    GC_FREE_SPACE_DIVISOR="6", GC_MARKERS="3"), 5)
        builds = (self.root / "build_args").read_text().splitlines()
        self.assertEqual(["--single-module" in args.split() for args in builds],
                         [True, False, False, True, True])
        self.assertEqual((self.root / "build_gc").read_text().splitlines(),
                         ["8 unset", "unset unset", "unset unset", "32 2", "6 3"])
        self.assertEqual((self.root / "build_heap").read_text().splitlines(),
                         ["2G 16G", "unset unset", "unset unset", "2G 16G", "2G 16G"])
        self.assertEqual((self.root / "run_heap").read_text().splitlines(), ["unset unset"])

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux suite compiler settings")
    def test_suite_respects_custom_gc_heap_sizes(self):
        self.assertEqual(self.build(GC_INITIAL_HEAP_SIZE="512M"), 1)
        self.assertEqual(self.build(GC_MAXIMUM_HEAP_SIZE="1G"), 1)
        self.assertEqual(self.build(GC_MAXIMUM_HEAP_SIZE="1G", NOIR_REBUILD_SPECS="1"), 2)
        self.assertEqual(self.build(GC_INITIAL_HEAP_SIZE="3G", GC_MAXIMUM_HEAP_SIZE="24G",
                                    NOIR_SPEC_LOW_MEMORY="1", NOIR_REBUILD_SPECS="1"), 3)
        self.assertEqual((self.root / "build_heap").read_text().splitlines(),
                         ["512M unset", "unset 1G", "3G 24G"])

    def test_focused_builds_keep_incremental_codegen(self):
        self.write("spec/functional_test/testers/js/one_spec.cr")
        self.write("spec/functional_test/testers/js/two_spec.yml")
        for index, target in enumerate(("js/one", "js/two"), 1):
            self.assertEqual(self.build(recipe="test-func-one", args=[target]), index)
        self.assertNotIn("--single-module", (self.root / "build_args").read_text())
        self.assertEqual((self.root / "build_gc").read_text().splitlines(),
                         ["unset unset", "unset unset"])
        self.assertEqual((self.root / "build_heap").read_text().splitlines(),
                         ["unset unset", "unset unset"])

    def test_toolchain_and_output_changes(self):
        self.assertEqual(self.build(), 1)
        self.assertEqual(self.build(VERSION="2"), 2)
        self.assertEqual(self.build(VERSION="2", NOIR_REBUILD_SPECS="1"), 3)
        self.write("bin/noir_spec", "external")
        self.assertEqual(self.build(VERSION="2"), 4)
        self.assertEqual(self.build(VERSION="2", CRYSTAL_OPTS="-Dexample"), 5)
        self.assertEqual(self.build(CRYSTAL_PATH="elsewhere"), 6)
        self.assertEqual(self.build(CRYSTAL_PATH="elsewhere"), 7)

    def test_failed_custom_path_build_preserves_the_cached_binary(self):
        self.assertEqual(self.build(), 1)
        binary = self.root / "bin/noir_spec"
        modified = binary.stat().st_mtime_ns
        self.assertEqual(self.build(False, ACTION="fail", CRYSTAL_PATH="elsewhere"), 2)
        self.assertEqual(binary.stat().st_mtime_ns, modified)
        self.assertEqual(self.build(), 2)

    def test_corrupt_stamp_is_replaced_after_one_successful_build(self):
        self.assertEqual(self.build(), 1)
        (self.root / "bin/noir_spec.stamp").write_bytes(b"\xff")
        self.assertEqual(self.build(), 2)
        self.assertEqual(self.build(), 2)

    def test_linked_source_directory_cannot_hide_changes(self):
        target = self.write("external/foo.cr", "original")
        (self.root / "src").mkdir()
        (self.root / "src/linked").symlink_to(target.parent, target_is_directory=True)
        self.assertEqual(self.build(), 1)
        target.write_text("changed")
        self.assertEqual(self.build(), 2)

    def test_unsuccessful_build_keeps_previous_binary(self):
        self.assertEqual(self.build(), 1)
        binary = self.root / "bin/noir_spec"
        inode = binary.stat().st_ino
        self.write("src/app.cr")
        self.assertEqual(self.build(False, ACTION="fail"), 2)
        self.assertEqual(self.build(False, ACTION="edit"), 3)
        self.assertEqual(binary.stat().st_ino, inode)
        self.assertEqual(self.build(), 4)

    def test_concurrent_requests_compile_once(self):
        with ThreadPoolExecutor(2) as pool:
            jobs = [pool.submit(self.build, ACTION="slow") for _ in range(2)]
            self.assertEqual([job.result() for job in jobs], [1, 1])
