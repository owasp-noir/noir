"""Exercise the compile gate with short stand-ins in a private TMPDIR."""

from contextlib import contextmanager
import os
from pathlib import Path
import select
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest


GATE = Path(__file__).resolve().parents[1] / "compile_gate.sh"


@unittest.skipUnless(os.name == "posix", "POSIX compile gate")
class CompileGateTest(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory(prefix="compile gate ")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.gate = self.root / "noir-compile-gate"
        self.env = dict(os.environ, TMPDIR=tmp.name, NOIR_COMPILE_SLOTS="1")

    def run_gate(self, *args, slots="1"):
        return subprocess.run([GATE, *args], cwd=self.root, capture_output=True,
                              env=dict(self.env, NOIR_COMPILE_SLOTS=slots),
                              timeout=10, text=True)

    def read_line(self, stream):
        self.assertTrue(select.select([stream], [], [], 10)[0], "gate did not respond")
        return stream.readline()

    @contextmanager
    def hold_slot(self, slots="1"):
        with subprocess.Popen([GATE, "/bin/sh", "-c", "echo ready; read -r release"],
                              cwd=self.root, env=dict(self.env, NOIR_COMPILE_SLOTS=slots),
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as holder:
            try:
                self.assertEqual(self.read_line(holder.stdout), "ready\n")
                yield
            finally:
                holder.communicate("release\n", timeout=10)
            self.assertEqual(holder.returncode, 0)

    def test_zero_bypasses_gate_and_preserves_arguments(self):
        result = self.run_gate("/bin/sh", "-c", 'echo "$1"; exit 17', "sh", "a b", slots="0")
        self.assertEqual((result.stdout, result.returncode), ("a b\n", 17))
        self.assertFalse(self.gate.exists())

    def test_invalid_limit_does_not_disable_the_gate(self):
        for limit in ("-1", "invalid"):
            with self.subTest(limit=limit):
                result = self.run_gate("/bin/true", slots=limit)
                self.assertEqual(result.returncode, 2)
                self.assertIn("NOIR_COMPILE_SLOTS", result.stderr)

    def test_failure_releases_slot(self):
        result = self.run_gate("/bin/sh", "-c", "exit 23")
        self.assertEqual(result.returncode, 23)
        self.assertFalse((self.gate / "slot0").exists())
        self.assertEqual(self.run_gate("/bin/true").returncode, 0)

    def test_skips_live_and_unpublished_legacy_slots(self):
        for i in range(2):
            (self.gate / f"slot{i}").mkdir(parents=True)
        pid = self.gate / "slot0/pid"
        pid.write_text(f"{os.getpid()}\n")
        result = self.run_gate("/bin/sh", "-c", "test -s noir-compile-gate/slot2/pid", slots="3")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(pid.read_text(), f"{os.getpid()}\n")
        self.assertTrue((self.gate / "slot1").is_dir())

    @unittest.skipUnless(sys.platform == "linux" and hasattr(os, "WNOWAIT"), "Linux zombie")
    def test_reclaims_exited_child_before_reaping(self):
        slot = self.gate / "slot0"
        slot.mkdir(parents=True)
        with subprocess.Popen(["/bin/true"]) as owner:
            os.waitid(os.P_PID, owner.pid, os.WEXITED | os.WNOWAIT)
            os.kill(owner.pid, 0)
            (slot / "pid").write_text(f"{owner.pid}\n")
            result = self.run_gate("/bin/true", slots="2")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertFalse(slot.exists(), "ignored the zombie and took slot1 instead")

    def test_takes_next_available_slot(self):
        with self.hold_slot(slots="2"):
            result = self.run_gate("/bin/sh", "-c", "test -s noir-compile-gate/slot1/pid", slots="2")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stderr, "")

    def check_wait(self, slots="1"):
        with self.hold_slot(slots):
            waiter = subprocess.Popen([GATE, "/bin/sh", "-c", "echo entered"],
                                      env=dict(self.env, NOIR_COMPILE_SLOTS=slots),
                                      cwd=self.root, stdout=subprocess.PIPE,
                                      stderr=subprocess.PIPE, text=True)
            self.addCleanup(waiter.communicate, timeout=10)
            self.assertIn("waiting", self.read_line(waiter.stderr))
            self.assertIsNone(waiter.poll())
        output, warnings = waiter.communicate(timeout=10)
        self.assertEqual((output, warnings, waiter.returncode), ("entered\n", "", 0))

    def test_waits_once_for_the_only_slot(self):
        self.check_wait()

    def test_waiter_can_take_slot_one_while_slot_zero_stays_busy(self):
        with self.hold_slot(slots="2"):
            self.check_wait(slots="2")

    def without_flock(self):
        tools = self.root / "tools"
        tools.mkdir()
        for name in ("mkdir", "rm", "grep", "sleep"):
            (tools / name).symlink_to(shutil.which(name))
        self.env["PATH"] = str(tools)

    def test_directory_gate_without_flock(self):
        self.without_flock()
        self.check_wait()

    def test_directory_gate_when_filesystem_rejects_flock(self):
        self.without_flock()
        flock = self.root / "tools/flock"
        flock.write_text("#!/bin/sh\nexit 69\n")
        flock.chmod(0o755)
        self.check_wait()

    @unittest.skipUnless(sys.platform == "linux" and shutil.which("flock"), "Linux flock")
    def test_single_slot_uses_blocking_lock_without_leaking_it(self):
        # Record polling without relying on the scheduler or a time limit.
        sleep = self.root / "sleep"
        sleep.write_text("#!/bin/sh\necho polled >> polling\n/bin/sleep 0.01\n")
        sleep.chmod(0o755)
        self.env["PATH"] = f"{self.root}:{self.env['PATH']}"
        self.check_wait()
        self.assertFalse((self.root / "polling").exists())
        result = self.run_gate("/bin/sh", "-c", "test ! -e /proc/self/fd/9")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_only_one_waiter_takes_over_a_dead_slot_without_flock(self):
        self.without_flock()
        slot = self.gate / "slot0"
        slot.mkdir(parents=True)
        with subprocess.Popen(["/bin/true"]) as previous:
            previous.wait()
            (slot / "pid").write_text(f"{previous.pid}\n")

        # Keep the winner inside the gate until every other process reports
        # waiting. A second winner would print "entered" instead.
        children = []
        try:
            for _ in range(3):
                child = subprocess.Popen([GATE, "/bin/sh", "-c", "echo entered; read -r release"],
                                         cwd=self.root, env=self.env, stdin=subprocess.PIPE,
                                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
                children.append(child)
            messages = [self.read_line(child.stdout) for child in children]
            self.assertEqual(messages.count("entered\n"), 1, messages)
            self.assertEqual(sum("waiting" in line for line in messages), 2, messages)
        finally:
            for child in children:
                child.stdin.write("release\n")
                child.stdin.flush()
            for child in children:
                child.communicate(timeout=10)
        self.assertEqual([child.returncode for child in children], [0, 0, 0])
        self.assertFalse(slot.exists())
