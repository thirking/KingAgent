#!/usr/bin/env python3
"""Exercise the embedded remote supervisor without SSH or an installed Agent CLI."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest
import uuid


SOURCE = Path(__file__).resolve().parents[2] / "Sources/KingAgent/Services/RemoteAgentProcess.swift"
SUPERVISOR = SOURCE.read_text().split('static let supervisor = #"""\n', 1)[1].split('\n"""#', 1)[0]


class RemoteAgentProcessTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix="kingagent-supervisor-test-")
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        self.token = str(uuid.uuid4()).upper()
        self.env = {**os.environ, "HOME": str(self.root), "TMPDIR": str(self.root)}
        if os.name == "nt":
            self.env["USERPROFILE"] = str(self.root)
        self.pids = []
        self.addCleanup(self.kill_remaining)

    def kill_remaining(self):
        for pid in self.pids:
            try:
                os.kill(pid, signal.SIGKILL if os.name != "nt" else signal.SIGTERM)
            except ProcessLookupError:
                pass

    def command(self, *arguments):
        return [sys.executable, "-u", "-c", SUPERVISOR, *arguments]

    def stop(self):
        return subprocess.run(self.command("stop", self.token), env=self.env,
                              capture_output=True, text=True, timeout=10)

    def launch(self, command):
        import base64
        process = subprocess.Popen(self.command("start", self.token,
                                   base64.b64encode(command.encode()).decode()),
                                   env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.addCleanup(self.reap, process)
        return process

    @staticmethod
    def reap(process):
        if process.poll() is None:
            process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=5)

    def wait_for_pids(self, path):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if path.exists():
                try:
                    self.pids = json.loads(path.read_text())
                    return
                except json.JSONDecodeError:
                    pass
            time.sleep(0.02)
        self.fail("fixture did not start")

    @staticmethod
    def running(pid):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return False
        if os.name != "nt":
            result = subprocess.run(["ps", "-p", str(pid), "-o", "stat="],
                                    capture_output=True, text=True, check=False)
            return bool(result.stdout.strip()) and not result.stdout.strip().startswith("Z")
        return True

    @unittest.skipIf(os.name == "nt", "POSIX process sessions")
    def test_stops_tool_in_another_process_group(self):
        import shlex
        pids = self.root / "pids.json"
        script = self.root / "agent.py"
        script.write_text(
            "import json, os, signal, subprocess, sys, time\n"
            "signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
            "child = subprocess.Popen([sys.executable, '-c', "
            "'import signal,time;signal.signal(signal.SIGTERM,signal.SIG_IGN);time.sleep(60)'], "
            "start_new_session=True)\n"
            f"open({str(pids)!r}, 'w').write(json.dumps([os.getpid(), child.pid]))\n"
            "time.sleep(60)\n"
        )
        self.launch(f"exec {shlex.quote(sys.executable)} {shlex.quote(str(script))}")
        self.wait_for_pids(pids)
        result = self.stop()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(any(self.running(pid) for pid in self.pids), "detached tool survived stop")

    @unittest.skipIf(os.name == "nt", "POSIX process sessions")
    def test_cleans_up_detached_tools_after_parent_exits(self):
        import shlex
        pids = self.root / "orphan-pids.json"
        script = self.root / "agent.py"
        script.write_text(
            "import json, subprocess, sys, time\n"
            "child = subprocess.Popen([sys.executable, '-c', 'import time;time.sleep(60)'], "
            "start_new_session=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)\n"
            f"open({str(pids)!r}, 'w').write(json.dumps([child.pid]))\n"
            "time.sleep(0.3)\n"
        )
        process = self.launch(f"exec {shlex.quote(sys.executable)} {shlex.quote(str(script))}")
        self.wait_for_pids(pids)
        process.wait(timeout=10)
        self.assertFalse(any(self.running(pid) for pid in self.pids), "orphaned detached tool survived")

    @unittest.skipIf(os.name == "nt", "POSIX file permissions and symbolic links")
    def test_rejects_symlinked_state_directory(self):
        target = self.root / "elsewhere"
        target.mkdir()
        (self.root / ".kingagent").symlink_to(target, target_is_directory=True)
        result = self.stop()
        self.assertNotEqual(result.returncode, 0, "supervisor trusted a symlinked state directory")
        self.assertEqual(list(target.iterdir()), [])

    def test_reap_empty_is_success(self):
        result = subprocess.run(self.command("reap"), env=self.env, capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), {"stopped": [], "failed": []})

    @unittest.skipIf(os.name == "nt", "POSIX process sessions")
    def test_reap_stops_live_run_and_ignores_finished(self):
        import shlex
        pids = self.root / "pids.json"
        script = self.root / "agent.py"
        script.write_text(
            "import json, os, signal, subprocess, sys, time\n"
            "signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
            "child = subprocess.Popen([sys.executable, '-c', "
            "'import signal,time;signal.signal(signal.SIGTERM,signal.SIG_IGN);time.sleep(60)'], "
            "start_new_session=True)\n"
            f"open({str(pids)!r}, 'w').write(json.dumps([os.getpid(), child.pid]))\n"
            "time.sleep(60)\n"
        )
        process = self.launch(f"exec {shlex.quote(sys.executable)} {shlex.quote(str(script))}")
        self.wait_for_pids(pids)
        finished = self.root / ".kingagent" / "runs" / "finished"
        finished.mkdir(mode=0o700)
        (finished / "state.json").write_text('{"pid": null}')
        result = subprocess.run(self.command("reap"), env=self.env, capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        payload = json.loads(result.stdout)
        self.assertEqual(payload["stopped"], [self.token])
        self.assertEqual(payload["failed"], [])
        self.assertFalse(any(self.running(pid) for pid in self.pids), "reap left a live run behind")
        process.wait(timeout=5)

    @unittest.skipIf(os.name == "nt", "POSIX file permissions")
    def test_reap_rejects_shared_state_directory(self):
        state = self.root / ".kingagent"
        state.mkdir(mode=0o777)
        state.chmod(0o777)
        result = subprocess.run(self.command("reap"), env=self.env, capture_output=True, text=True, timeout=10)
        self.assertNotEqual(result.returncode, 0, "reap trusted a shared state directory")
        self.assertEqual(list(state.iterdir()), [])

    @unittest.skipIf(os.name == "nt", "POSIX file permissions and symbolic links")
    def test_reap_rejects_symlinked_state_directory(self):
        target = self.root / "elsewhere"
        target.mkdir()
        (self.root / ".kingagent").symlink_to(target, target_is_directory=True)
        result = subprocess.run(self.command("reap"), env=self.env, capture_output=True, text=True, timeout=10)
        self.assertNotEqual(result.returncode, 0, "reap trusted a symlinked state directory")
        self.assertEqual(list(target.iterdir()), [])

    @unittest.skipIf(os.name == "nt", "POSIX file permissions")
    def test_rejects_shared_state_directory(self):
        state = self.root / ".kingagent"
        state.mkdir(mode=0o777)
        state.chmod(0o777)
        result = self.stop()
        self.assertNotEqual(result.returncode, 0, "supervisor trusted a shared state directory")
        self.assertEqual(list(state.iterdir()), [])

    @unittest.skipUnless(os.name == "nt", "requires native Windows Job Objects")
    def test_cleans_up_tools_after_parent_exits(self):
        pids = self.root / "pids.json"
        script = self.root / "agent.py"
        script.write_text(
            "import json, subprocess, sys, time\n"
            "child = subprocess.Popen([sys.executable, '-c', 'import time;time.sleep(60)'], "
            "stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)\n"
            f"open({str(pids)!r}, 'w').write(json.dumps([child.pid]))\n"
            "time.sleep(0.3)\n"
        )
        quote = lambda value: "'" + str(value).replace("'", "''") + "'"
        process = self.launch(f"& {quote(sys.executable)} {quote(script)}")
        self.wait_for_pids(pids)
        process.wait(timeout=10)
        time.sleep(0.1)
        self.assertFalse(any(self.running(pid) for pid in self.pids), "orphaned Windows tool survived")


if __name__ == "__main__":
    unittest.main(verbosity=2)
