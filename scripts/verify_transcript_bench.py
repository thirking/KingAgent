#!/usr/bin/env python3
"""量 2000 条合成消息：全部建成文本视图，对比只建窗口内的那些。"""
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def main():
    env = dict(os.environ)
    env.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    source_root = ROOT / "Sources/KingAgent"
    sources = [
        source_root / "Views/MarkdownText.swift",
        source_root / "Support/SyntaxHighlight.swift",
    ]
    with tempfile.TemporaryDirectory(prefix="kingagent-transcript-bench-") as directory:
        binary = Path(directory) / "transcript-bench"
        subprocess.run([
            "xcrun", "swiftc", "-swift-version", "6", "-parse-as-library",
            *map(str, sources),
            str(ROOT / "scripts/tests/TranscriptBench.swift"),
            "-o", str(binary),
        ], env=env, check=True)
        subprocess.run([str(binary)], env=env, check=True, timeout=180)


if __name__ == "__main__":
    main()
