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

    def start_waiter(self, slots, command="echo entered"):
        waiter = subprocess.Popen([GATE, "/bin/sh", "-c", command],
                                  env=dict(self.env, NOIR_COMPILE_SLOTS=slots),
                                  cwd=self.root, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, text=True)
        self.addCleanup(waiter.communicate, timeout=10)
        self.assertIn("waiting", self.read_line(waiter.stderr))
        self.assertIsNone(waiter.poll())
        return waiter

    def check_wait(self, slots="1"):
        with self.hold_slot(slots):
            waiter = self.start_waiter(slots)
        output, warnings = waiter.communicate(timeout=10)
        self.assertEqual((output, warnings, waiter.returncode), ("entered\n", "", 0))

    def test_waits_once_for_the_only_slot(self):
        self.check_wait()

    def test_waiter_can_take_slot_one_while_slot_zero_stays_busy(self):
        with self.hold_slot(slots="2"):
            self.check_wait(slots="2")

    def install_tool(self, name, script):
        path = self.root / name
        path.write_text("#!/bin/sh\n" + script)
        path.chmod(0o755)
        self.env["PATH"] = f"{self.root}:{self.env['PATH']}"

    @unittest.skipUnless(sys.platform == "linux" and shutil.which("flock"), "Linux flock")
    def test_watcher_releases_queue_before_running_command(self):
        # Tell the parent when the watcher owns the queue instead of
        # depending on the duration of the gate's initial short retry.
        self.env["PYTHON"] = sys.executable
        self.install_tool("python3", 'echo watching\nexec "$PYTHON" "$@"\n')
        with self.hold_slot(slots="2"):
            with self.hold_slot(slots="2"):
                check = 'test ! -e /proc/self/fd/8 && test ! -e /proc/self/fd/9'
                waiter = self.start_waiter("2", check)
                self.assertEqual(self.read_line(waiter.stdout), "watching\n")
            out, err = waiter.communicate(timeout=10)
            self.assertEqual((waiter.returncode, out, err), (0, "", ""))

    @unittest.skipUnless(sys.platform == "linux" and shutil.which("flock"), "Linux flock")
    def test_unavailable_pidfds_fall_back_once(self):
        self.install_tool("python3", "echo attempted >> attempts\nexit 1\n")
        self.install_tool("sleep", "if [ -f attempts ]; then echo polling; fi\nexec /bin/sleep 0.05\n")
        with self.hold_slot(slots="2"):
            with self.hold_slot(slots="2"):
                waiter = self.start_waiter("2")
                self.assertEqual(self.read_line(waiter.stdout), "polling\n")
            out, err = waiter.communicate(timeout=10)
            self.assertTrue(out.endswith("entered\n"))
            self.assertEqual((waiter.returncode, err), (0, ""))
            self.assertEqual((self.root / "attempts").read_text(), "attempted\n")

    @unittest.skipUnless(hasattr(os, "pidfd_open"), "Linux pidfds")
    def test_watcher_distinguishes_releases_from_unpublished_owners(self):
        helper = GATE.with_name("wait_for_compile.py")
        command = [sys.executable, "-IS", helper, self.gate, "1"]
        slot = self.gate / "slot0"
        for state, expected in (("released", 0), ("unpublished", 1), ("invalid", 1)):
            with self.subTest(state=state):
                if state == "unpublished":
                    slot.mkdir(parents=True)
                elif state == "invalid":
                    (slot / "pid").write_text("invalid\n")
                result = subprocess.run(command, capture_output=True, timeout=10)
                self.assertEqual((result.returncode, result.stderr), (expected, b""))

    @unittest.skipUnless(hasattr(os, "pidfd_open") and hasattr(os, "WNOWAIT"), "Linux pidfds")
    def test_watcher_falls_back_for_an_already_exited_owner(self):
        slot = self.gate / "slot0"
        slot.mkdir(parents=True)
        with subprocess.Popen(["/bin/true"]) as owner:
            os.waitid(os.P_PID, owner.pid, os.WEXITED | os.WNOWAIT)
            (slot / "pid").write_text(f"{owner.pid}\n")
            helper = GATE.with_name("wait_for_compile.py")
            result = subprocess.run([sys.executable, "-IS", helper, self.gate, "1"],
                                    capture_output=True, timeout=10)
            self.assertEqual((result.returncode, result.stderr), (1, b""))

    @unittest.skipUnless(sys.platform == "linux", "Linux descriptor locks")
    def test_contended_build_preserves_open_descriptors(self):
        self.install_tool("sleep", 'if [ -f "$READY" ]; then echo retry; else : > "$READY"; fi\n'
                                   'exec /bin/sleep 0.02\n')
        for fd in (8, 9):
            with self.subTest(fd=fd), self.hold_slot(slots="2"):
                with self.hold_slot(slots="2"):
                    env = dict(self.env, NOIR_COMPILE_SLOTS="2", READY=f"ready{fd}")
                    command = ["/bin/sh", "-c", f'exec {fd}>result{fd}; exec "$@"', "sh",
                               GATE, "/bin/sh", "-c", f"echo done >&{fd}"]
                    waiter = subprocess.Popen(command, env=env, cwd=self.root, text=True,
                                              stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                    self.addCleanup(waiter.communicate, timeout=10)
                    self.assertIn("waiting", self.read_line(waiter.stderr))
                    self.assertEqual(self.read_line(waiter.stdout), "retry\n")
                _, err = waiter.communicate(timeout=10)
                self.assertEqual((waiter.returncode, err), (0, ""))
                self.assertEqual((self.root / f"result{fd}").read_text(), "done\n")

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
        self.install_tool("sleep", "echo polled >> polling\nexec /bin/sleep 0.01\n")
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
