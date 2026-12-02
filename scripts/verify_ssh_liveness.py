#!/usr/bin/env python3
"""Compile SSHClient against a fake ssh and check dead-link detection."""
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def main():
    env = dict(os.environ)
    developer = env.get("DEVELOPER_DIR", "/Applications/Xcode_26.3.app/Contents/Developer")
    if not Path(developer).is_dir():
        fallback = "/Applications/Xcode.app/Contents/Developer"
        if Path(fallback).is_dir():
            developer = fallback
    env["DEVELOPER_DIR"] = developer
    sources = [
        ROOT / "Sources/KingAgent/Models/HostProfile.swift",
        ROOT / "Sources/KingAgent/Models/RemoteOSKind.swift",
        ROOT / "Sources/KingAgent/Support/ShellQuoting.swift",
        ROOT / "Sources/KingAgent/Services/RemoteAgentProcess.swift",
        ROOT / "Sources/KingAgent/Services/SSHLiveness.swift",
        ROOT / "Sources/KingAgent/Services/SSHClient.swift",
        ROOT / "scripts/tests/SSHLivenessHarness.swift",
    ]
    with tempfile.TemporaryDirectory(prefix="kingagent-ssh-liveness-") as directory:
        binary = Path(directory) / "verify-ssh-liveness"
        subprocess.run([
            "xcrun", "swiftc", "-swift-version", "6", "-parse-as-library",
            *map(str, sources), "-o", str(binary),
        ], env=env, check=True)
        subprocess.run([str(binary)], env=env, check=True, timeout=60)


if __name__ == "__main__":
    main()
