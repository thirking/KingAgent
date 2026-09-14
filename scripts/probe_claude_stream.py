#!/usr/bin/env python3
"""Probe Claude Code stream-json stdin/stdout protocol."""
import json
import os
import subprocess
import time

def main() -> None:
    cmd = [
        "claude",
        "-p",
        "--input-format", "stream-json",
        "--output-format", "stream-json",
        "--verbose",
        "--dangerously-skip-permissions",
        "--replay-user-messages",
    ]
    print("launch", " ".join(cmd))
    p = subprocess.Popen(
        cmd,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        cwd=os.path.expanduser("~/Source/KingAgent"),
        bufsize=1,
    )

    def reader(stream, tag: str) -> None:
        for line in stream:
            line = line.rstrip("\n")
            if not line:
                continue
            print(f"[{tag}]", line[:300])
        print(f"[{tag}] EOF")

    import threading
    threading.Thread(target=reader, args=(p.stdout, "out"), daemon=True).start()
    threading.Thread(target=reader, args=(p.stderr, "err"), daemon=True).start()

    time.sleep(2)
    msg = {
        "type": "user",
        "message": {
            "role": "user",
            "content": "Reply with exactly: PONG",
        },
    }
    line = json.dumps(msg, ensure_ascii=False) + "\n"
    print(">> send", line.strip())
    assert p.stdin is not None
    p.stdin.write(line)
    p.stdin.flush()

    # wait up to 90s
    try:
        p.wait(timeout=90)
        print("exit", p.returncode)
    except subprocess.TimeoutExpired:
        print("still running; closing stdin")
        p.stdin.close()
        try:
            p.wait(timeout=15)
            print("exit after close", p.returncode)
        except subprocess.TimeoutExpired:
            p.kill()
            print("killed")


if __name__ == "__main__":
    main()
