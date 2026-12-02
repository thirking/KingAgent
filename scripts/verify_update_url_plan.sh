#!/usr/bin/env bash
set -euo pipefail

plan() {
  env -u UPDATE_FEED_URL -u UPDATE_DOWNLOAD_BASE_URL -u UPDATE_DMG_URL -u PUBLIC_RELEASE_REPO \
    "$@" scripts/package_app.sh --plan
}

expect_download() {
  local expected="$1" output
  shift
  output="$(plan "$@")"
  if ! grep -Fxq "update_download=${expected}" <<< "$output"; then
    echo "error: expected update_download=${expected}; got:" >&2
    echo "$output" >&2
    exit 1
  fi
}

expect_missing_tag_error() {
  local output
  if output="$(plan "$@" 2>&1)" || [[ "$output" != *"must use /releases/download/${tag}/"* ]]; then
    echo "error: expected a GitHub Release tag validation failure; got:" >&2
    echo "$output" >&2
    exit 1
  fi
}

baseline="$(plan)"
echo "$baseline"
tag="$(sed -n 's/^tag=//p' <<< "$baseline")"
dmg="KingAgent-${tag#v}-macos.dmg"
repo=thirking/KingAgent
base="https://github.com/${repo}/releases/download"
tagged_url="${base}/${tag}/${dmg}"

expect_missing_tag_error "UPDATE_DOWNLOAD_BASE_URL=${base}/" "PUBLIC_RELEASE_REPO=${repo}"
expect_missing_tag_error "UPDATE_DMG_URL=${base}/${dmg}"
expect_missing_tag_error "UPDATE_DOWNLOAD_BASE_URL=${base}/v0.0.0"
expect_download "$tagged_url" "PUBLIC_RELEASE_REPO=${repo}"
expect_download "$tagged_url" "UPDATE_DOWNLOAD_BASE_URL=${base}/${tag}/"
expect_download "${tagged_url}?download=1" "UPDATE_DMG_URL=${tagged_url}?download=1"
expect_download "https://example.com/updates/${dmg}" "UPDATE_DOWNLOAD_BASE_URL=https://example.com/updates"
echo "Verified update URL packaging plans."
