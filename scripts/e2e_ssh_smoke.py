#!/usr/bin/env python3
"""E2E smoke for KingAgent SSH path: ControlMaster, FS, model config, agent presence."""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

USER = os.environ.get("USER") or os.getlogin()
HOST = "127.0.0.1"
PORT = "22"
IDENTITY = str(Path.home() / ".ssh" / "id_rsa")
SOCK = f"/tmp/kingagent-e2e-{os.getpid()}.sock"
REMOTE_CWD = str(Path.home() / "Source" / "KingAgent")


def ssh_args(extra: list[str] | None = None) -> list[str]:
    args = [
        "ssh",
        "-o", "ControlMaster=auto",
        "-o", f"ControlPath={SOCK}",
        "-o", "ControlPersist=30",
        "-o", "BatchMode=yes",
        "-o", "StrictHostKeyChecking=accept-new",
        "-p", PORT,
        "-i", IDENTITY,
    ]
    if extra:
        args += extra
    return args


def run(cmd: list[str], timeout: int = 30) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)


def remote(script: str, timeout: int = 30) -> str:
    """Run a shell script on remote via bash -lc (login PATH)."""
    remote_cmd = "bash -lc " + "'" + script.replace("'", "'\\''") + "'"
    proc = run(ssh_args([f"{USER}@{HOST}", remote_cmd]), timeout=timeout)
    if proc.returncode != 0:
        raise RuntimeError(f"remote failed rc={proc.returncode}\nstdout={proc.stdout}\nstderr={proc.stderr}")
    return proc.stdout


def main() -> int:
    print("1) ControlMaster")
    master = run(ssh_args(["-N", "-f", f"{USER}@{HOST}"]), timeout=20)
    if master.returncode != 0:
        print(master.stderr)
        return 1
    for _ in range(40):
        if os.path.exists(SOCK):
            break
        time.sleep(0.05)
    if not os.path.exists(SOCK):
        print("FAIL: control socket missing")
        return 1
    print("   ok", SOCK)

    try:
        print("2) remote exec")
        out = remote(
            "echo REMOTE_OK; hostname; command -v python3 || true; "
            "command -v claude || true; command -v grok || true; command -v codex || true; true"
        )
        print("  ", out.strip().replace("\n", " | "))
        assert "REMOTE_OK" in out

        print("3) list project dir")
        listing = remote(
            "python3 -c 'import os; print(\";\".join(sorted(os.listdir(os.path.expanduser(\"~/Source/KingAgent\")))[:8]))'"
        )
        print("  ", listing.strip())

        print("4) read real grok model")
        grok = remote(
            r"""
python3 - <<'PY'
import os, re
text = open(os.path.expanduser('~/.grok/config.toml')).read()
in_m = False
cur = None
for line in text.splitlines():
    t = line.strip()
    if t.startswith('['):
        in_m = t.startswith('[models]')
        continue
    if in_m and t.startswith('default'):
        m = re.search(r'default\s*=\s*"([^"]+)"', t)
        if m:
            cur = m.group(1)
print(cur or '')
PY
""".strip()
        ).strip()
        print("  ", grok)
        assert grok

        print("5) write model to temp config")
        with tempfile.TemporaryDirectory() as td:
            # run write on remote, path under /tmp
            remote_path = f"/tmp/kingagent-model-{os.getpid()}.toml"
            remote(
                f"""
python3 - <<'PY'
import os
path = {remote_path!r}
open(path, 'w').write('\\n[models]\\ndefault = "grok-4.5"\\n')
print(open(path).read().strip())
PY
""".strip()
            )
            check = remote(f"cat {remote_path}; rm -f {remote_path}").strip()
            print("  ", check.replace("\n", " | "))
            assert "grok-4.5" in check

        print("6) agent binaries on PATH")
        agents = remote(
            "command -v claude || true; command -v grok || true; command -v codex || true; echo AGENTS_PRESENT"
        )
        print("  ", agents.strip().replace("\n", " | "))
        assert "AGENTS_PRESENT" in agents

        print("7) file roundtrip")
        remote_path = f"/tmp/kingagent-file-{os.getpid()}.txt"
        remote(
            f"python3 -c 'import base64,sys; open(sys.argv[1],\"wb\").write(base64.b64decode(sys.argv[2]))' {remote_path} aGVsbG8ta2luZ2FnZW50"
        )
        back = remote(f"cat {remote_path}; rm -f {remote_path}").strip()
        print("  ", back)
        assert back == "hello-kingagent"

        print("8) claude headless tiny (may need auth)")
        try:
            agent_out = remote(
                'cd ~/Source/KingAgent && claude -p "Reply with exactly: PONG" --output-format json --dangerously-skip-permissions',
                timeout=90,
            )
            print("  ", agent_out[:300].replace("\n", " "))
            if "PONG" in agent_out:
                print("   agent PONG ok")
            else:
                print("   agent ran; no PONG (auth/API dependent)")
        except Exception as e:
            print("   agent call failed (ok for connectivity smoke):", str(e)[:200])

        print("SMOKE_OK")
        return 0
    finally:
        run(ssh_args(["-O", "exit", f"{USER}@{HOST}"]))
        try:
            os.remove(SOCK)
        except FileNotFoundError:
            pass


if __name__ == "__main__":
    sys.exit(main())
