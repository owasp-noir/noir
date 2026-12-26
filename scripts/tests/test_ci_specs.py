"""Exercise the suite runner without compiling Crystal or installing just."""

import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest


RUNNER = Path(__file__).resolve().parents[1] / "ci_specs.sh"


class SuiteRunnerTest(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)

    def run_specs(self, mode, script, **overrides):
        binary = self.root / "runner"
        binary.write_text("#!/bin/sh\n" + script)
        binary.chmod(0o755)
        env = dict(os.environ, GITHUB_ACTIONS="false")
        env.pop("NOIR_SPEC_JOBS", None)
        env.pop("GC_MARKERS", None)
        env.update(overrides)
        return subprocess.run(["bash", RUNNER, binary, mode], cwd=self.root,
                              env=env, capture_output=True, text=True)

    def test_parallel_failure_reports_both_groups(self):
        result = self.run_specs("split", """
echo "$* markers=${GC_MARKERS:-unset}"
[ "$*" != "--tag ~functional" ]
""")
        self.assertEqual(result.returncode, 1)
        markers = "2" if sys.platform.startswith("linux") else "unset"
        for tag in ("~functional", "functional"):
            self.assertIn(f"--tag {tag} markers={markers}", result.stdout)
        self.assertNotIn("::group::", result.stdout)

    def test_ci_modes_keep_explicit_gc_settings_and_log_order(self):
        modes = {"split": ["--tag ~functional", "--tag functional"],
                 "order": ["", "--order random"]}
        modes["full"] = modes["order"] + modes["split"]
        for mode, expected in modes.items():
            result = self.run_specs(mode, 'echo "run $* markers=$GC_MARKERS"',
                                    GC_MARKERS="3", GITHUB_ACTIONS="true")
            self.assertEqual(result.returncode, 0, result.stderr)
            lines = [s for s in result.stdout.splitlines() if s.startswith("run ")]
            self.assertEqual(lines, [f"run {args} markers=3" for args in expected])
            self.assertEqual(result.stdout.count("::endgroup::"), len(expected))

    def test_full_waits_for_both_order_checks_and_keeps_running_after_failure(self):
        result = self.run_specs("full", """
case "$*" in
    "") sleep 0.1; touch default_done; exit 1 ;;
    "--order random") sleep 0.1; touch random_done ;;
    *) test -f default_done && test -f random_done && echo "finished $*" ;;
esac
""")
        self.assertEqual(result.returncode, 1)
        self.assertIn("finished --tag ~functional", result.stdout)
        self.assertIn("finished --tag functional", result.stdout)

    def test_serial_split_runs_both_groups_even_after_failure(self):
        result = self.run_specs("split", """
if [ "$*" = "--tag ~functional" ]; then
    sleep 0.1
    touch unit_done
    exit 1
fi
test -f unit_done && echo functional_ran
""", NOIR_SPEC_JOBS="1")
        self.assertEqual(result.returncode, 1)
        self.assertIn("functional_ran", result.stdout)

    def test_invalid_job_count_does_not_start_tests(self):
        result = self.run_specs("full", "touch started", NOIR_SPEC_JOBS="0")
        self.assertEqual(result.returncode, 2)
        self.assertFalse((self.root / "started").exists())
