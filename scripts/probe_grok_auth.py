#!/usr/bin/env python3
"""Probe grok's auth state, and sample what `grok login --device-auth` prints.

Two modes:

  status  Read ~/.grok/auth.json and derive a login state. Read-only.
  login   Start `grok login --device-auth` against an ISOLATED config dir and
          capture its output. Isolation is the default because a successful
          login always rewrites credentials, even when no human approved
          anything (see the contract notes below); pass --real-home only when
          you actually mean to touch ~/.grok. Both the isolated auth.json and
          the real one are hashed before and after, so a leak shows up
          immediately.

Token material is never printed: only field presence, lengths, and timestamps.

Observed contract for `grok login --device-auth` -- grok 1.0.30, macOS arm64,
measured 2026-09-17 via non-TTY subprocess (no pty):

  * Works without a TTY, so the app does not need forceTTY.
  * Everything goes to stderr; stdout carries a single newline byte. Anything
    reading the device code must read stderr -- SSHClient.run returns stdout
    only, so the login path has to use makeExecProcess and read stderr itself.
  * Shape, after stripping ANSI (seen: ESC[90m..ESC[0m, ESC[K):

        To sign in, open this URL in your browser:

          https://accounts.x.ai/oauth2/device?user_code=BJB3-X7W8

        Confirm this code in your browser:

          BJB3-X7W8

        Waiting for authorization...

        ✓ Signed in as <email>

  * Two endings, and the difference decides the UI: with no usable credential
    the run BLOCKS on "Waiting for authorization..." until someone opens the
    URL and approves, then writes auth.json; with a reusable refresh_token it
    returns success on its own. Do not assume the first looks like the second.
    One isolated run here finished on its own in ~20s with nobody touching a
    browser -- but a later identical run blocked and timed out, so that was most
    likely a short post-authorization consent window, not self-healing. A
    refresh_token is the only dependable no-human path.
  * A successful run rewrites auth.json with a fresh access/refresh pair, so
    auth.json being written is expected, not a bug.
"""
import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone

AUTH_PATH = os.path.expanduser("~/.grok/auth.json")
CONFIG_PATH = os.path.expanduser("~/.grok/config.toml")
GROK = shutil.which("grok") or os.path.expanduser("~/.local/bin/grok")

# Any of these marks an entry as credential-bearing. Field names come from the
# real file; entry keys themselves vary (`https://auth.x.ai::<uuid>` locally,
# `https://accounts.x.ai/sign-in` in grok's own docs), so key names are never matched.
CRED_FIELDS = ("key", "refresh_token", "expires_at")
INFO_FIELDS = ("auth_mode", "email", "principal_type", "oidc_issuer", "user_id")


def parse_ts(raw):
    if not isinstance(raw, str) or not raw.strip():
        return None
    s = raw.strip().replace("Z", "+00:00")
    try:
        dt = datetime.fromisoformat(s)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt


def digest(path):
    if not os.path.exists(path):
        return None
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()[:16], os.path.getmtime(path)


def load_entries(path):
    if not os.path.exists(path):
        return None
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
    if not isinstance(data, dict):
        return {}
    return {k: v for k, v in data.items() if isinstance(v, dict)}


def describe(v):
    out = {}
    for name in CRED_FIELDS:
        if name not in v:
            continue
        if name == "expires_at":
            out["expires_at"] = str(v[name])
        else:
            out[name] = "len=%d" % len(str(v[name]))
    for name in INFO_FIELDS:
        if name in v:
            out[name] = str(v[name])
    exp = parse_ts(v.get("expires_at"))
    if exp is not None:
        delta = (exp - datetime.now(timezone.utc)).total_seconds() / 3600.0
        out["expires_in_hours"] = round(delta, 2)
    return out


def classify(entries, now):
    """Three states, split by what the user has to do -- not by whether a token
    happens to be expired. An expired access token with a refresh_token is
    self-healing (grok rotates it on next run), so calling that "logged out"
    would send the user through a login flow they don't need.

      valid           credential present and unexpired -- nothing to do
      refreshable     expired, but refresh_token present -- CLI renews silently
      login_required  no credential, or expired with no refresh_token
    """
    if entries is None:
        return "login_required", "auth.json does not exist"
    usable = [v for v in entries.values() if any(f in v for f in CRED_FIELDS)]
    if not usable:
        return "login_required", "no entry carries %s" % "/".join(CRED_FIELDS)

    live, stale, unknown = [], [], []
    for v in usable:
        exp = parse_ts(v.get("expires_at"))
        if exp is None:
            unknown.append(v)
        elif exp > now:
            live.append(v)
        else:
            stale.append(v)

    if live:
        return "valid", "%d entry(ies) unexpired" % len(live)
    if unknown:
        return "valid", "%d entry(ies) with unparsable expiry" % len(unknown)
    if any(v.get("refresh_token") for v in stale):
        return "refreshable", "expired but refresh_token present (CLI renews on next run)"
    return "login_required", "expired and no refresh_token (reauth required)"


def cmd_status(args):
    now = datetime.now(timezone.utc)
    entries = load_entries(args.auth_path)
    state, why = classify(entries, now)

    print("auth_path:", args.auth_path)
    print("exists:", os.path.exists(args.auth_path))
    d = digest(args.auth_path)
    if d:
        print("sha256[:16]:", d[0], "mtime:", datetime.fromtimestamp(d[1]).isoformat())
    print("state:", state)
    print("reason:", why)
    print("entries:", 0 if not entries else len(entries))
    if entries:
        for key, value in entries.items():
            print("  entry %r" % key)
            for k, v in describe(value).items():
                print("    %s: %s" % (k, v))
    return 0


def cmd_login(args):
    if args.real_home:
        grok_home = None
        auth_path = AUTH_PATH
        env = None
        print("!! using the REAL ~/.grok -- this rewrites your credentials")
    else:
        grok_home = args.grok_home or tempfile.mkdtemp(prefix="grok-login-probe-")
        os.makedirs(grok_home, exist_ok=True)
        auth_path = os.path.join(grok_home, "auth.json")
        env = dict(os.environ, GROK_HOME=grok_home)
        print("GROK_HOME:", grok_home, "(isolated)")
    print("auth under test:", auth_path)

    before = digest(auth_path)
    print("auth.json before:", before[0] if before else "(absent)")
    print("grok:", GROK)

    cmd = [GROK, "login", "--device-auth"]
    print("cmd:", " ".join(cmd))
    print("timeout: %ds" % args.timeout)
    sys.stdout.flush()

    started = time.time()
    try:
        p = subprocess.run(cmd, capture_output=True, text=True,
                           timeout=args.timeout, env=env)
        out, err, rc = p.stdout or "", p.stderr or "", p.returncode
        print("\n=== exited rc=%d after %.1fs ===" % (rc, time.time() - started))
    except subprocess.TimeoutExpired as exc:
        out = exc.stdout or ""
        err = exc.stderr or ""
        if isinstance(out, bytes):
            out = out.decode("utf-8", "replace")
        if isinstance(err, bytes):
            err = err.decode("utf-8", "replace")
        print("\n=== TIMEOUT after %.1fs (process killed) ===" % (time.time() - started))

    print("--- stdout (%d bytes) ---" % len(out))
    print(out)
    print("--- stderr (%d bytes) ---" % len(err))
    print(err)

    after = digest(auth_path)
    print("auth.json after:", after[0] if after else "(absent)")
    print("auth.json written:", before != after)

    if grok_home is not None:
        real = digest(AUTH_PATH)
        print("real ~/.grok/auth.json sha16:",
              (real[0] if real else "(absent)"),
              "<-- must equal the value printed before this run")
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest="mode", required=True)
    status = sub.add_parser("status", help="read-only auth.json inspection")
    status.add_argument("--auth-path", default=AUTH_PATH,
                        help="inspect a different auth.json (for fixture-based checks)")
    login = sub.add_parser("login", help="sample `grok login --device-auth` output")
    login.add_argument("--timeout", type=int, default=25)
    login.add_argument("--grok-home", default=None,
                       help="config dir to log into (default: a fresh temp dir)")
    login.add_argument("--real-home", action="store_true",
                       help="use the real ~/.grok; REWRITES your credentials")

    args = ap.parse_args()
    if args.mode == "status":
        return cmd_status(args)
    return cmd_login(args)


if __name__ == "__main__":
    sys.exit(main())
