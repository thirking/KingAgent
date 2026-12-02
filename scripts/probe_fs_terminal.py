#!/usr/bin/env python3
"""Probe FS + terminal-related remote behavior on local unix and Windows PS hosts."""
from __future__ import annotations

import getpass
import json
import os
import subprocess

IDENTITY = os.path.expanduser("~/.ssh/id_rsa")
USER = getpass.getuser()


def hosts() -> list[tuple[str, str]]:
    rows = [("local", f"{USER}@127.0.0.1")]
    windows = os.environ.get("KA_WINDOWS_SSH_HOST", "").strip()
    if windows:
        rows.append(("windows", windows))
    else:
        print("note: KA_WINDOWS_SSH_HOST is unset; skipping the Windows host")
    return rows


def ssh(host: str, remote: str, timeout: int = 25) -> subprocess.CompletedProcess:
    return subprocess.run(
        [
            "ssh",
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=8",
            "-o", "StrictHostKeyChecking=accept-new",
            "-i", IDENTITY,
            host,
            remote,
        ],
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def main() -> None:
    for name, host in hosts():
        print("=" * 20, name, host)
        p = ssh(host, "$PSVersionTable.PSVersion.ToString()")
        is_ps = p.returncode == 0 and p.stdout.strip()[:1].isdigit()
        print("powershell?", is_ps, "rc", p.returncode, "out", repr(p.stdout[:60]), "err", repr(p.stderr[:80]))

        if is_ps:
            script = r"""
$ErrorActionPreference='Stop'
$p = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath('~')
Write-Output "HOME=$p"
$items = @(Get-ChildItem -LiteralPath $p -Force -ErrorAction Stop | Select-Object -First 5 | ForEach-Object {
  [PSCustomObject]@{
    name=$_.Name
    path=$_.FullName
    isDirectory=[bool]$_.PSIsContainer
    size=[int64]$(if($_.PSIsContainer){0}else{$_.Length})
    modifiedAt=[double][DateTimeOffset]::new($_.LastWriteTimeUtc).ToUnixTimeSeconds()
  }
})
[PSCustomObject]@{items=$items} | ConvertTo-Json -Compress -Depth 4
"""
            p2 = ssh(host, script)
            print("list rc", p2.returncode)
            print("stdout:", p2.stdout[:500])
            print("stderr:", p2.stderr[:300])
            # parse check
            try:
                raw = p2.stdout.strip().lstrip("﻿")
                obj = json.loads(raw)
                print("parsed keys", obj.keys() if isinstance(obj, dict) else type(obj))
                print("n items", len(obj.get("items") or []))
            except Exception as e:
                print("JSON parse fail", e)

            p3 = ssh(
                host,
                "Get-Content -LiteralPath (Join-Path $HOME '.claude/settings.json') -Raw -ErrorAction SilentlyContinue | Select-Object -First 1",
            )
            print("read settings rc", p3.returncode, "len", len(p3.stdout), "head", p3.stdout[:120].replace("\n", " "))
        else:
            p2 = ssh(
                host,
                "export PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"; "
                "python3 -c 'import os,json; p=os.path.expanduser(\"~\"); "
                "names=sorted(os.listdir(p))[:5]; print(json.dumps(names))'",
            )
            print("unix list", p2.returncode, p2.stdout[:200], p2.stderr[:100])

        # PTY-ish: force tty request
        p4 = ssh(host, "echo TTY_TEST; tty; echo SHELL=$SHELL")
        print("tty cmd", p4.returncode, p4.stdout[:120].replace("\n", " | "), p4.stderr[:80])


if __name__ == "__main__":
    main()
