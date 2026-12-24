"""Exercise the linked-binary cache keys against a real Git index."""

from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "ci_binary_keys.sh"


class BinaryKeysTest(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        subprocess.run(["git", "init", "-q"], cwd=self.root, check=True)

    def keys(self):
        subprocess.run(["git", "add", "-A"], cwd=self.root, check=True)
        result = subprocess.check_output(["bash", SCRIPT], cwd=self.root, text=True)
        return dict(line.split("=") for line in result.splitlines())

    def write(self, name, content="test"):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)
        return path

    def test_checkout_path_is_part_of_the_key(self):
        self.write("src/noir.cr")
        previous = self.keys()
        with TemporaryDirectory() as other:
            new_root = Path(other) / "checkout"
            self.root.rename(new_root)
            self.root = new_root
            current = self.keys()
        for target in ("app", "spec"):
            self.assertNotEqual(current[target], previous[target])

    def test_runtime_data_reuses_both_binaries(self):
        before = self.keys()
        for name in ("spec/functional_test/fixtures/crystal/app.cr",
                     "spec/functional_test/testers/crystal/app_spec.yml",
                     "docs/static/schemas/report-v1.schema.json"):
            self.write(name)
        self.assertEqual(self.keys(), before)

    def test_spec_sources_only_rebuild_the_suite(self):
        previous = self.keys()
        for name in ("spec/suite.cr", "spec/unit_test/cli/example_spec.cr",
                     "spec/support/data_testers.cr", "scripts/scoreboard.cr",
                     "spec/functional_test/testers/crystal/app_spec.cr"):
            self.write(name)
            current = self.keys()
            self.assertEqual(current["app"], previous["app"], name)
            self.assertNotEqual(current["spec"], previous["spec"], name)
            previous = current

    def test_build_inputs_invalidate_both_binaries(self):
        previous = self.keys()
        for name in ("src/noir.cr", "src/tagger/rules/example.yml", "src/ext/parser.c",
                     "shard.lock", "shard.yml", ".github/workflows/ci.yml",
                     "scripts/ci_binary_keys.sh"):
            self.write(name)
            current = self.keys()
            for target in ("app", "spec"):
                self.assertNotEqual(current[target], previous[target], name)
            previous = current

    def test_same_content_rename_invalidates_both_binaries(self):
        source = self.write("src/old.cr")
        previous = self.keys()
        source.rename(self.root / "src/new.cr")
        current = self.keys()
        for target in ("app", "spec"):
            self.assertNotEqual(current[target], previous[target])
