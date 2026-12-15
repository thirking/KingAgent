#!/usr/bin/env python3
"""Run the real AgentBridge against a local SSH/CLI fixture; no remote host needed."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[1]


def main():
    env = dict(os.environ)
    env.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    if powershell := shutil.which("pwsh"):
        env["KINGAGENT_TEST_POWERSHELL"] = powershell
    source_root = ROOT / "Sources/KingAgent"
    sources = sorted((source_root / "Models").glob("*.swift"))
    # UpdateChecker reads AppInfo from KingAgentApp.swift. That file is @main,
    # so this harness cannot compile it; the stop test does not exercise updates.
    sources += sorted(p for p in (source_root / "Services").glob("*.swift")
                      if p.name not in {"SSHClient.swift", "UpdateChecker.swift"})
    sources += [source_root / p for p in [
        "AppModel.swift",
        "Support/ShellQuoting.swift",
        "Support/ImagePayload.swift",
        "Support/ThinkingSummary.swift",
    ]]
    with tempfile.TemporaryDirectory(prefix="kingagent-stop-test-") as directory:
        binary = Path(directory) / "verify-stop"
        subprocess.run([
            "xcrun", "swiftc", "-swift-version", "6", "-parse-as-library",
            *map(str, sources),
            str(ROOT / "scripts/tests/AgentStopHarness.swift"), "-o", str(binary),
        ], env=env, check=True)
        env["HOME"] = directory
        env["CFFIXED_USER_HOME"] = directory
        fixture = ROOT / "scripts/tests/agent_permission_fixture.py"
        subprocess.run([str(binary), str(fixture)], env=env, check=True, timeout=60)
    subprocess.run(["python3", str(ROOT / "scripts/tests/verify_remote_agent_process.py")],
                   check=True, timeout=60)


if __name__ == "__main__":
    main()
