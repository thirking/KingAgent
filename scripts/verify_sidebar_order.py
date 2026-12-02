#!/usr/bin/env python3
"""Compile and run the sidebar-order harness. No remote host."""
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def main():
    env = dict(os.environ)
    env.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    source_root = ROOT / "Sources/KingAgent"
    sources = sorted((source_root / "Models").glob("*.swift"))
    sources += [
        source_root / "Services/HostStore.swift",
        source_root / "Services/TranscriptArchive.swift",
    ]
    with tempfile.TemporaryDirectory(prefix="kingagent-sidebar-order-") as directory:
        binary = Path(directory) / "verify-sidebar-order"
        subprocess.run([
            "xcrun", "swiftc", "-swift-version", "6", "-parse-as-library",
            *map(str, sources),
            str(ROOT / "scripts/tests/SidebarOrderHarness.swift"),
            "-o", str(binary),
        ], env=env, check=True)
        env["HOME"] = directory
        env["CFFIXED_USER_HOME"] = directory
        subprocess.run([str(binary)], env=env, check=True, timeout=60)


if __name__ == "__main__":
    main()
