"""Integration tests for ruto check. Requires Ruto, Crystal and installed shards."""

import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory
import unittest


ROOT = Path(__file__).resolve().parents[2]


class AmebaCheckTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        subprocess.run(["ruto", "_ensure-ameba"], cwd=ROOT, check=True)

    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        (self.root / "bin").mkdir()
        (self.root / "bin/ameba").symlink_to(ROOT / "bin/ameba")
        shutil.copy(ROOT / "Rutofile", self.root)
        self.config = self.root / ".ameba.yml"
        self.config.write_text("{}\n")
        self.source = self.root / "sample.cr"
        self.source.write_text('puts "1234567890"\n')
        self.cache = self.root / "bin/ameba-clean.json"

    def check(self, success=True, cached=True):
        result = subprocess.run(["ruto", "check"], cwd=self.root, text=True,
                                env=dict(os.environ, NOIR_LINT_CACHE="1" if cached else "0"),
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.assertEqual(result.returncode == 0, success, result.stdout)
        return result.stdout

    def test_changed_contents_and_failed_results_are_checked_again(self):
        (self.root / "other.cr").write_text("puts 42\n")
        self.assertIn("Inspecting 2 files", self.check())
        self.assertNotIn("Inspecting", self.check())
        original = self.source.stat()
        self.source.write_text("puts nil.not_nil!\n")
        self.assertEqual(self.source.stat().st_size, original.st_size)
        os.utime(self.source, ns=(original.st_atime_ns, original.st_mtime_ns))
        for _ in range(2):
            output = self.check(False)
            self.assertIn("Inspecting 1 file", output)
            self.assertIn("Lint/NotNil", output)

    def test_early_batch_failure_and_clean_files_survive_a_partial_run(self):
        for i in range(520):
            (self.root / f"clean_{i}.cr").write_text("puts 42\n")
        bad = self.root / "bad.cr"
        bad.write_text("puts nil.not_nil!\n")
        self.assertIn("files with issues 1", self.check(False))
        self.assertIn("Inspecting 1 file\n", self.check(False))
        bad.unlink()
        self.assertNotIn("Inspecting", self.check())

    def test_oversized_source_runs_alone_and_preserves_adjacent_failures(self):
        (self.root / "a.cr").write_text("puts nil.not_nil!\n")
        (self.root / "large.cr").write_text("# " + "x" * (1024 * 1024) + "\n")
        self.source.write_text("puts nil.not_nil!\n")
        output = self.check(False)
        self.assertEqual(output.count("Inspecting 1 file\n"), 3)
        self.assertLess(output.index("a.cr:"), output.index("sample.cr:"))
        self.assertIn("checked 3  |  cached 0  |  files with issues 2", output)
        self.assertIn("checked 2  |  cached 1  |  files with issues 2", self.check(False))

    def test_empty_file_set_drops_old_clean_results(self):
        self.check()
        self.source.unlink()
        self.assertIn("checked 0  |  cached 0  |  files with issues 0", self.check())
        self.source.write_text("puts 42\n")
        self.assertIn("Inspecting 1 file", self.check())

    def test_config_changes_and_renames_invalidate_clean_results(self):
        self.config.write_text("Naming/Filename:\n  Enabled: false\n")
        self.source.rename(self.root / "BadName.cr")
        self.check()
        self.config.write_text("{}\n")
        self.assertIn("Naming/Filename", self.check(False))
        path = self.root / "BadName.cr"
        path.rename(self.source)
        self.check()
        self.source.rename(path)
        self.assertIn("Naming/Filename", self.check(False))

    def test_rule_exclusions_match_direct_cli_and_respect_config_changes(self):
        self.config.write_text("Lint/NotNil:\n  Excluded: [sample.cr, 'nested/**/*.cr']\n")
        (self.root / "nested").mkdir()
        for path in (self.source, self.root / "nested/other.cr", self.root / "outside.cr"):
            path.write_text("puts nil.not_nil!\n")
        for cached in (False, True):
            output = self.check(False, cached=cached)
            self.assertIn("outside.cr", output)
            self.assertNotIn("sample.cr", output)
            self.assertNotIn("other.cr", output)
        (self.root / "outside.cr").unlink()
        self.check()
        self.config.write_text("{}\n")
        output = self.check(False)
        self.assertIn("sample.cr", output)
        self.assertIn("other.cr", output)

    def test_partial_snapshot_keeps_nested_paths_and_rule_exclusions(self):
        self.config.write_text("Lint/NotNil:\n  Excluded: [nested/allowed.cr]\n")
        self.check()
        nested = self.root / "nested"
        nested.mkdir()
        allowed = nested / "allowed.cr"
        denied = nested / "denied.cr"
        for path in (allowed, denied):
            path.write_text("puts nil.not_nil!\n")
        output = self.check(False)
        self.assertIn("checked 2  |  cached 1", output)
        self.assertIn("nested/denied.cr", output)
        self.assertNotIn("nested/allowed.cr", output)
        denied.write_text("puts 42\n")
        self.assertIn("checked 1  |  cached 2", self.check())
        self.assertIn("checked 0  |  cached 3", self.check())

    def test_cache_damage_and_forced_full_run(self):
        self.check()
        self.cache.write_text('{"sample.cr":')
        self.assertIn("Inspecting 1 file", self.check())
        self.assertNotIn("Inspecting", self.check())
        self.assertIn("Inspecting 1 file", self.check(cached=False))

    def test_unusable_cache_does_not_block_checks_or_hide_lint_errors(self):
        self.cache.mkdir()
        self.assertIn("Inspecting 1 file", self.check())
        self.source.write_text("puts nil.not_nil!\n")
        self.assertIn("Lint/NotNil", self.check(False))

    def test_new_and_removed_files_and_direct_cli(self):
        self.check()
        new = self.root / "new_file.cr"
        new.write_text("puts 42\n")
        self.assertIn("Inspecting 1 file\n", self.check())
        new.unlink()
        self.check()
        new.write_text("puts 42\n")
        self.assertIn("Inspecting 1 file\n", self.check())
        result = subprocess.run(["./bin/ameba", "--no-color"], cwd=self.root, text=True,
                                env=dict(os.environ, NOIR_LINT_CACHE="1"),
                                capture_output=True, check=True)
        self.assertIn("Inspecting 2 files", result.stdout)

    def test_lint_skips_compiler_copy_during_compact_builds(self):
        shutil.copy(ROOT / ".ameba.yml", self.config)
        copy = self.root / "bin/tmp123/stdlib/compiler/crystal/example.cr"
        copy.parent.mkdir(parents=True)
        copy.write_text("puts nil.not_nil!\n")
        self.source.write_text("puts nil.not_nil!\n")
        output = self.check(False)
        self.assertIn("sample.cr", output)
        self.assertNotIn("example.cr", output)

    def test_formatter_still_checks_files_excluded_from_lint(self):
        self.config.write_text("Excluded: [excluded.cr]\n")
        self.check()
        excluded = self.root / "excluded.cr"
        excluded.write_text("puts nil.not_nil!\n")
        self.check()
        excluded.write_text("puts    123\n")
        self.assertIn("excluded.cr", self.check(False))
