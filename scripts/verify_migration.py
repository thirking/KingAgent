#!/usr/bin/env python3
"""编译并运行旧 tree.json 的拆文件迁移测试。不连远端。"""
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
        source_root / "Services/ConversationExport.swift",
    ]
    with tempfile.TemporaryDirectory(prefix="kingagent-migration-") as directory:
        binary = Path(directory) / "verify-migration"
        subprocess.run([
            "xcrun", "swiftc", "-swift-version", "6", "-parse-as-library",
            *map(str, sources),
            str(ROOT / "scripts/tests/MigrationHarness.swift"),
            "-o", str(binary),
        ], env=env, check=True)
        subprocess.run([str(binary)], env=env, check=True, timeout=60)


if __name__ == "__main__":
    main()
