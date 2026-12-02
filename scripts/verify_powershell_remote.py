#!/usr/bin/env python3
"""Verify PowerShell-aware remote command shape against the Windows SSH host."""
import os
import subprocess

IDENTITY = os.path.expanduser("~/.ssh/id_rsa")
SOCK = "/tmp/ka-ps-test.sock"

PS_PATH = '$env:Path = "$env:USERPROFILE\\.local\\bin;C:\\Program Files\\nodejs;C:\\Program Files\\Git\\cmd;$env:Path"; '


def windows_host() -> str:
    host = os.environ.get("KA_WINDOWS_SSH_HOST", "").strip()
    if not host:
        raise SystemExit("KA_WINDOWS_SSH_HOST is not set (expected user@host).")
    return host


def ssh(host: str, *args: str, timeout: int = 25) -> subprocess.CompletedProcess:
    return subprocess.run(
        [
            "ssh",
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=8",
            "-o", f"ControlPath={SOCK}",
            "-i", IDENTITY,
            host,
            *args,
        ],
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def main() -> None:
    host = windows_host()
    subprocess.run(
        [
            "ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8",
            "-o", f"ControlPath={SOCK}", "-o", "ControlMaster=auto",
            "-o", "ControlPersist=20", "-i", IDENTITY, "-N", "-f", host,
        ],
        check=True,
    )
    try:
        p = ssh(host, "$PSVersionTable.PSVersion.ToString()")
        print("detect", p.returncode, p.stdout.strip()[:80], p.stderr.strip()[:80])

        probe = PS_PATH + "Write-Output PROBE_OK; Get-Command claude | Select-Object -Expand Source; Write-Output HOME=$HOME"
        p2 = ssh(host, probe)
        print("probe", p2.returncode)
        print(p2.stdout)
        print("ERR", p2.stderr[:300] if p2.stderr else "")

        # claude one-shot shape (don't wait for full agent if slow — just --help)
        help_cmd = PS_PATH + "Set-Location $HOME; claude --help | Select-Object -First 3"
        p3 = ssh(host, help_cmd, timeout=30)
        print("claude help", p3.returncode, p3.stdout[:200], p3.stderr[:150])
    finally:
        subprocess.run(
            ["ssh", "-o", f"ControlPath={SOCK}", "-O", "exit", host],
            capture_output=True,
        )


if __name__ == "__main__":
    main()
