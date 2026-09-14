#!/usr/bin/env python3
"""Verify PowerShell-aware remote command shape against the Windows SSH host."""
import os
import subprocess

HOST = "user@192.168.1.10"
IDENTITY = os.path.expanduser("~/.ssh/id_rsa")
SOCK = "/tmp/ka-ps-test.sock"

PS_PATH = '$env:Path = "$env:USERPROFILE\\.local\\bin;C:\\Program Files\\nodejs;C:\\Program Files\\Git\\cmd;$env:Path"; '


def ssh(*args: str, timeout: int = 25) -> subprocess.CompletedProcess:
    return subprocess.run(
        [
            "ssh",
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=8",
            "-o", f"ControlPath={SOCK}",
            "-i", IDENTITY,
            HOST,
            *args,
        ],
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def main() -> None:
    subprocess.run(
        [
            "ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8",
            "-o", f"ControlPath={SOCK}", "-o", "ControlMaster=auto",
            "-o", "ControlPersist=20", "-i", IDENTITY, "-N", "-f", HOST,
        ],
        check=True,
    )
    try:
        p = ssh("$PSVersionTable.PSVersion.ToString()")
        print("detect", p.returncode, p.stdout.strip()[:80], p.stderr.strip()[:80])

        probe = PS_PATH + "Write-Output PROBE_OK; Get-Command claude | Select-Object -Expand Source; Write-Output HOME=$HOME"
        p2 = ssh(probe)
        print("probe", p2.returncode)
        print(p2.stdout)
        print("ERR", p2.stderr[:300] if p2.stderr else "")

        # claude one-shot shape (don't wait for full agent if slow — just --help)
        help_cmd = PS_PATH + "Set-Location $HOME; claude --help | Select-Object -First 3"
        p3 = ssh(help_cmd, timeout=30)
        print("claude help", p3.returncode, p3.stdout[:200], p3.stderr[:150])
    finally:
        subprocess.run(
            ["ssh", "-o", f"ControlPath={SOCK}", "-O", "exit", HOST],
            capture_output=True,
        )


if __name__ == "__main__":
    main()
