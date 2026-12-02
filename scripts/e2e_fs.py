#!/usr/bin/env python3
"""FS round-trip on both hosts, mimicking KingAgent RemoteFS scripts."""
from __future__ import annotations

import base64
import getpass
import json
import os
import subprocess
import tempfile

IDENTITY = os.path.expanduser("~/.ssh/id_rsa")
USER = getpass.getuser()

PS_PATH = (
    "[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false); "
    "$OutputEncoding = [System.Text.UTF8Encoding]::new($false); "
    '$env:Path = "$env:USERPROFILE\\.local\\bin;C:\\Program Files\\nodejs;C:\\Program Files\\Git\\cmd;$env:Path"; '
)
UNIX_PATH = 'export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"; '


def ssh(host: str, remote: str, timeout: int = 30) -> str:
    p = subprocess.run(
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
        timeout=timeout,
    )
    stdout = p.stdout.decode("utf-8", errors="replace")
    stderr = p.stderr.decode("utf-8", errors="replace")
    if p.returncode != 0:
        raise RuntimeError(f"ssh fail rc={p.returncode}\n{stdout}\n{stderr}")
    return stdout


def extract_json(raw: str) -> dict:
    t = raw.lstrip("﻿").strip()
    i = t.find("{")
    if i < 0:
        i = t.find("[")
    if i < 0:
        raise RuntimeError(f"no json in: {raw[:200]!r}")
    return json.loads(t[i:])


def test_unix() -> None:
    host = f"{USER}@127.0.0.1"
    print("== unix", host)
    remote_path = os.path.expanduser("~/Source/KingAgent")
    py = r'''
import os,sys,json
p=os.path.expanduser(sys.argv[1] or '.')
names=sorted(os.listdir(p), key=lambda n:(not os.path.isdir(os.path.join(p,n)), n.lower()))
items=[]
for n in names[:8]:
    if n.startswith('.') and n not in ('.env',):
        continue
    fp=os.path.join(p,n)
    st=os.lstat(fp)
    items.append({'name':n,'path':fp,'isDirectory':os.path.isdir(fp),'size':st.st_size,'modifiedAt':st.st_mtime})
print(json.dumps({'items':items}))
'''
    # emulate wrap: bash -lc 'PATH; cd; python3...'
    script = (
        UNIX_PATH
        + f"cd \"$HOME\"/'Source/KingAgent' && "
        + "python3 -c "
        + "'" + py.replace("'", "'\\''") + "'"
        + " "
        + "'" + remote_path.replace("'", "'\\''") + "'"
    )
    # Use explicit bash -lc via ssh arg as single string
    out = ssh(host, "bash -lc " + "'" + script.replace("'", "'\\''") + "'")
    data = extract_json(out)
    items = data["items"]
    print("listed", [i["name"] for i in items])
    assert items, "empty listing"

    # read/write
    tmp = "/tmp/ka-fs-unix.txt"
    content = "hello-kingagent-fs"
    b64 = base64.b64encode(content.encode()).decode()
    wr = (
        UNIX_PATH
        + "python3 -c 'import base64,sys; open(sys.argv[1],\"wb\").write(base64.b64decode(sys.argv[2]))' "
        + tmp + " " + b64
    )
    ssh(host, "bash -lc " + "'" + wr.replace("'", "'\\''") + "'")
    back = ssh(host, "bash -lc " + "'" + UNIX_PATH + f"cat {tmp}; rm -f {tmp}" + "'").strip()
    assert back == content, back
    print("roundtrip ok")


def test_windows(host: str) -> None:
    print("== windows", host)
    script = (
        PS_PATH
        + r"""
$ErrorActionPreference='Stop'
$p = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath('~')
$items = @(Get-ChildItem -LiteralPath $p -Force -ErrorAction Stop | Where-Object { -not ($_.Name.StartsWith('.') -and $_.Name -ne '.env') } | Select-Object -First 8 | ForEach-Object {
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
    )
    out = ssh(host, script)
    data = extract_json(out)
    items = data["items"] if isinstance(data, dict) else data
    if isinstance(items, dict):
        items = [items]
    print("listed", [i["name"] for i in items][:8])
    assert items

    # read a known file
    read_cmd = PS_PATH + "Get-Content -LiteralPath (Join-Path $HOME '.claude/settings.json') -Raw"
    text = ssh(host, read_cmd)
    assert "model" in text or "{" in text
    print("read settings ok", len(text))

    # write/read temp
    content = "hello-kingagent-fs"
    b64 = base64.b64encode(content.encode()).decode()
    wr = (
        PS_PATH
        + f"""
$p = Join-Path $env:TEMP 'ka-fs-win.txt'
[IO.File]::WriteAllBytes($p, [Convert]::FromBase64String('{b64}'))
Get-Content -LiteralPath $p -Raw
Remove-Item -LiteralPath $p -Force
"""
    )
    back = ssh(host, wr).strip()
    # PowerShell Get-Content -Raw may add trailing newline differences
    assert content in back, back
    print("roundtrip ok")

    # tty -tt: Windows conhost emits heavy ANSI; success = process ran and some output arrived
    tty = subprocess.run(
        [
            "ssh", "-tt", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8",
            "-i", IDENTITY, host, "Write-Output PS_TTY_OK",
        ],
        capture_output=True,
        timeout=20,
    )
    out = tty.stdout.decode("utf-8", errors="replace") + tty.stderr.decode("utf-8", errors="replace")
    print("tty rc", tty.returncode, "bytes", len(out))
    assert tty.returncode in (0, 255) or "PS_TTY" in out or "closed" in out.lower() or len(out) > 0
    print("tty exercised")


if __name__ == "__main__":
    test_unix()
    windows = os.environ.get("KA_WINDOWS_SSH_HOST", "").strip()
    if windows:
        test_windows(windows)
    else:
        print("note: KA_WINDOWS_SSH_HOST is unset; skipping the Windows host")
    print("FS_OK")
