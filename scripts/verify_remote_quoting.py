#!/usr/bin/env python3
import os
from pathlib import Path
import subprocess

SOCK = "/tmp/ka-path-test.sock"
IDENTITY = os.path.expanduser("~/.ssh/id_rsa")
CHECKOUT = Path(__file__).resolve().parents[1]
WORKDIR = "~/" + CHECKOUT.relative_to(Path.home()).as_posix() if CHECKOUT.is_relative_to(Path.home()) else str(CHECKOUT)


def quote(v: str) -> str:
    return "'" + v.replace("'", "'\\''") + "'"


def cd_prefix(path: str) -> str:
    p = path.strip()
    if p.startswith("~/"):
        return 'cd "$HOME"/' + quote(p[2:]) + " && "
    return "cd " + quote(p) + " && "


PATH_PREFIX = 'export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"; '


def main() -> None:
    subprocess.run(
        [
            "ssh", "-o", "BatchMode=yes", "-i", IDENTITY,
            "-o", f"ControlPath={SOCK}",
            "-o", "ControlMaster=auto", "-o", "ControlPersist=5",
            "-N", "-f", "localhost",
        ],
        check=True,
    )
    script = (
        PATH_PREFIX
        + cd_prefix(WORKDIR)
        + 'echo PATH=$PATH; command -v grok; command -v claude; command -v codex'
    )
    arg = "bash -lc " + quote(script)
    print("ARG:", arg)
    p = subprocess.run(
        ["ssh", "-o", "BatchMode=yes", "-i", IDENTITY, "-o", f"ControlPath={SOCK}", "localhost", arg],
        capture_output=True,
        text=True,
        timeout=20,
    )
    print("rc", p.returncode)
    print(p.stdout)
    print("ERR", p.stderr)

    # exact grok one-shot shape
    prompt = "你好"
    grok_script = (
        PATH_PREFIX
        + cd_prefix(WORKDIR)
        + "grok --single "
        + quote(prompt)
        + " --output-format streaming-json"
    )
    grok_arg = "bash -lc " + quote(grok_script)
    print("GROK_SCRIPT:", grok_script)
    # parse check only
    parse = grok_script.replace("grok --single", "echo PROMPT", 1)
    p2 = subprocess.run(
        ["ssh", "-o", "BatchMode=yes", "-i", IDENTITY, "-o", f"ControlPath={SOCK}", "localhost", "bash -lc " + quote(parse)],
        capture_output=True,
        text=True,
        timeout=20,
    )
    print("parse", p2.returncode, p2.stdout.strip(), p2.stderr.strip())

    subprocess.run(["ssh", "-o", f"ControlPath={SOCK}", "-O", "exit", "localhost"], capture_output=True)


if __name__ == "__main__":
    main()
