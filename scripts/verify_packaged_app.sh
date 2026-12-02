#!/usr/bin/env bash
# Prove a just-built KingAgent.app can load its SwiftPM resource bundles.
#
# `swift build` emits resource_bundle_accessor.swift for the executable that
# only checks Bundle.main.bundleURL (the .app root) and the absolute .build
# path on the machine that compiled the binary, then calls fatalError.
# codesign --verify --strict rejects bundles placed next to Contents/
# ("unsealed contents present in the bundle root").
#
# The app therefore keeps KingAgent_KingAgent.bundle and
# SwiftTerm_SwiftTerm.bundle under Contents/Resources and resolves them from
# there (AppResources, and SwiftTerm 1.20's own shader lookup). This script
# fails if that layout is missing, if Sources call Bundle.module, if strict
# signing fails, or if the packaged binary prints "could not load resource
# bundle" / cannot see the resources it ships.

set -euo pipefail

if [[ "$#" -ne 1 ]]; then
  echo "usage: scripts/verify_packaged_app.sh /path/to/KingAgent.app" >&2
  exit 1
fi

APP="$1"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

if [[ ! -d "$APP" ]]; then
  echo "error: app not found: $APP" >&2
  exit 1
fi

python3 - "$ROOT" <<'PY'
import sys
from pathlib import Path

root = Path(sys.argv[1])

def code_line(text, lineno, line):
    code = line.split("//", 1)[0]
    if "Bundle.module" in code:
        return f"{text}:{lineno}: {line.strip()}"
    return None

def scan_swift(directory):
    hits = []
    if not directory.is_dir():
        return hits
    for path in sorted(directory.rglob("*.swift")):
        text = path.read_text(encoding="utf-8")
        while True:
            start = text.find("/*")
            end = text.find("*/", start + 2) if start != -1 else -1
            if start == -1 or end == -1:
                break
            text = text[:start] + ("\n" * text[start:end + 2].count("\n")) + text[end + 2:]
        for lineno, line in enumerate(text.splitlines(), 1):
            hit = code_line(path, lineno, line)
            if hit:
                hits.append(hit)
    return hits

sources = root / "Sources"
hits = scan_swift(sources)
if hits:
    sys.stderr.write("error: executable sources call Bundle.module; that accessor fatalErrors in a packaged app.\n")
    sys.stderr.write("Use AppResources.bundle instead.\n")
    sys.stderr.write("\n".join(hits) + "\n")
    sys.exit(1)

checkouts = root / ".build" / "checkouts"
found = [path for path in checkouts.iterdir() if path.is_dir() and path.name.lower() == "swiftterm"] if checkouts.is_dir() else []
if len(found) != 1:
    sys.stderr.write("error: expected one SwiftTerm checkout under .build/checkouts after swift build.\n")
    sys.exit(1)
term_hits = scan_swift(found[0] / "Sources")
if term_hits:
    sys.stderr.write("error: SwiftTerm sources now call Bundle.module.\n")
    sys.stderr.write("Its shader lookup must keep searching Contents/Resources, or the packaged terminal will crash.\n")
    sys.stderr.write("\n".join(term_hits) + "\n")
    sys.exit(1)
print(f"note: {found[0].name} sources do not call Bundle.module")
PY

root_entries=""
while IFS= read -r entry; do
  root_entries="${root_entries}$(basename "$entry") "
done < <(find "$APP" -mindepth 1 -maxdepth 1 | sort)
# Trailing space from the loop; compare the exact sealed layout.
if [[ "$root_entries" != "Contents " ]]; then
  echo "error: app root must contain only Contents so codesign --strict stays valid (found: ${root_entries:-<empty>})" >&2
  exit 1
fi

resources="$APP/Contents/Resources"
for name in KingAgent_KingAgent.bundle SwiftTerm_SwiftTerm.bundle; do
  if [[ ! -d "$resources/$name" ]]; then
    echo "error: missing $resources/$name" >&2
    echo "error: AppResources and SwiftTerm look here. The .app root is not a valid place for these bundles." >&2
    if [[ -d "$APP/$name" ]]; then
      echo "error: found $name at the .app root instead" >&2
    fi
    exit 1
  fi
  if [[ -e "$APP/$name" ]]; then
    echo "error: $name is also at the .app root; codesign --strict rejects unsealed root contents" >&2
    exit 1
  fi
done

if ! find "$resources/SwiftTerm_SwiftTerm.bundle" \( -name 'Shaders.metal' -o -name '*.metallib' \) | grep -q .; then
  echo "error: SwiftTerm_SwiftTerm.bundle has neither Shaders.metal nor a metallib" >&2
  find "$resources/SwiftTerm_SwiftTerm.bundle" >&2 || true
  exit 1
fi

bin="$APP/Contents/MacOS/KingAgent"
if [[ ! -x "$bin" ]]; then
  echo "error: missing executable $bin" >&2
  exit 1
fi
file "$bin"

accessor=""
while IFS= read -r path; do
  case "$path" in
    *KingAgent*resource_bundle_accessor.swift) accessor="$path"; break ;;
  esac
done < <(find "$ROOT/.build" -name resource_bundle_accessor.swift)
if [[ -n "$accessor" ]] && grep -q "could not load resource bundle" "$accessor"; then
  echo "note: generated accessor still fatalErrors ($(basename "$(dirname "$accessor")")/resource_bundle_accessor.swift); the app must not call Bundle.module"
fi

echo "codesign --verify --deep --strict $APP"
if ! codesign --verify --deep --strict --verbose=2 "$APP"; then
  echo "error: strict codesign verification failed." >&2
  echo "error: keep resource bundles inside Contents/Resources; do not add files next to Contents/." >&2
  exit 1
fi

log="$(mktemp "${TMPDIR:-/tmp}/kingagent-resource-verify.XXXXXX")"
home="$(mktemp -d "${TMPDIR:-/tmp}/kingagent-resource-home.XXXXXX")"
cleanup() {
  rm -rf "$home"
  rm -f "$log"
}
trap cleanup EXIT

# Subshell so an inherited PACKAGE_RESOURCE_BUNDLE_PATH cannot point the
# probe at the CI .build directory. `unset` is safe when the variable is absent.
(
  unset PACKAGE_RESOURCE_BUNDLE_PATH
  unset PACKAGE_RESOURCE_BUNDLE_URL
  export HOME="$home"
  export CFFIXED_USER_HOME="$home"
  export KA_VERIFY_RESOURCES=1
  exec "$bin"
) >"$log" 2>&1 &
pid=$!
# `kill -0` stays true for a zombie, so polling it never observes a normal
# exit. Wait on the app, and let a side process kill it if it is still up.
(
  sleep 20
  kill -9 "$pid" 2>/dev/null || true
) &
watchdog=$!
set +e
wait "$pid"
status=$?
set -e
kill "$watchdog" 2>/dev/null || true
wait "$watchdog" 2>/dev/null || true

if [[ "$status" -eq 137 ]]; then
  echo "error: packaged app did not finish the resource probe within 20s" >&2
  cat "$log" >&2 || true
  exit 1
fi
if grep -F -q "could not load resource bundle" "$log"; then
  echo "error: packaged app fatalErrored while loading a resource bundle" >&2
  cat "$log" >&2 || true
  exit 1
fi
if [[ "$status" -ne 0 ]]; then
  echo "error: packaged app resource probe exited $status" >&2
  cat "$log" >&2 || true
  exit 1
fi
if ! grep -F -q "resource verification ok" "$log"; then
  echo "error: packaged app did not confirm its resource bundles" >&2
  cat "$log" >&2 || true
  exit 1
fi
cat "$log"
echo "packaged app loaded KingAgent and SwiftTerm resource bundles"
