#!/usr/bin/env bash
set -euo pipefail

kind="$1"
target="$2"
appcast="dist/appcast.json"
case "$kind" in
  installer)
    if ! url="$(jq -er '.items[0].downloadURL | strings | select(startswith("https://"))' "$appcast")"; then
      echo "error: ${appcast} must contain a public HTTPS downloadURL." >&2
      exit 1
    fi
    ;;
  feed) url="$target" ;;
  *) echo "usage: $0 installer DMG | feed URL" >&2; exit 2 ;;
esac

body="$(mktemp)"
trap 'rm -f "$body"' EXIT

verify_response() {
  local status
  status="$(curl -q --fail --silent --show-error --location --globoff \
    --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 45 \
    --header 'Cache-Control: no-cache' \
    --output "$body" --write-out '%{http_code}' -- "$url")" || return 1
  if [[ "$status" != 200 ]]; then
    echo "error: ${kind} URL returned HTTP ${status}." >&2
    return 1
  fi
  if [[ "$kind" == installer ]]; then
    cmp -s "$target" "$body" && return 0
    echo "error: downloadURL did not return the packaged DMG." >&2
  else
    if jq -e --slurpfile local_feed "$appcast" '
      $local_feed[0].items[0] as $expected
      | (.version == null or .version == 1) and (.items | type == "array")
        and any(.items[];
          (.version | tostring) == $expected.version and (.build | tostring) == $expected.build
          and .downloadURL == $expected.downloadURL)
    ' "$body" >/dev/null; then
      return 0
    fi
    echo "error: public appcast does not contain this version, build and downloadURL." >&2
  fi
  return 1
}

# GitHub and CDNs can briefly return stale or missing assets after upload.
for attempt in 1 2 3 4 5; do
  if verify_response; then
    echo "Verified public ${kind}: ${url}"
    exit 0
  fi
  if [[ "$attempt" != 5 ]]; then
    sleep 5
  fi
done
echo "error: could not verify public ${kind}: ${url}" >&2
exit 1
