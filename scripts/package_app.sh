#!/usr/bin/env bash
# Assemble KingAgent.app and a drag-install DMG from the SwiftPM executable.
#
# Usage:
#   scripts/package_app.sh          # release build -> dist/
#   scripts/package_app.sh --plan   # print version and signing plan, then exit
#
# Version and build come from the string literals in
# Sources/KingAgent/KingAgentApp.swift (AppInfo.version / AppInfo.build).
# Set RELEASE_TAG=vX.Y.Z to require that the tag matches AppInfo.version.
#
# Signing and notarization are optional. Empty variables produce an ad-hoc
# signed app and still write the DMG. A half-configured set skips that step
# with a warning. A complete set that Apple then rejects fails the script.
#
# Developer ID (both required to enable it):
#   APPLE_CERTIFICATE            base64-encoded Developer ID Application .p12
#   APPLE_CERTIFICATE_PASSWORD   password for that .p12
#   APPLE_SIGNING_IDENTITY       optional; default is the Developer ID
#                                Application identity inside the .p12
# Notarization via App Store Connect API (preferred; all three):
#   APPLE_API_KEY                AuthKey .p8 text, or base64 of that file
#   APPLE_API_KEY_ID
#   APPLE_API_ISSUER
# Notarization via Apple ID (all three):
#   APPLE_ID
#   APPLE_APP_SPECIFIC_PASSWORD
#   APPLE_TEAM_ID
#
# In-app updates read a public appcast.json. These are optional; an empty
# set still produces the DMG and writes dist/appcast.json with a blank URL.
#
#   UPDATE_FEED_URL            public https URL baked into Info.plist as
#                              KAUpdateFeedURL
#   UPDATE_DOWNLOAD_BASE_URL   public https directory; the appcast links
#                              <base>/KingAgent-<version>-macos.dmg.
#                              GitHub Release bases must end in the release tag.
#   UPDATE_DMG_URL             full https URL of this DMG; overrides the base
#   PUBLIC_RELEASE_REPO        owner/name of a public repo. When the URLs
#                              above are empty, the feed and the DMG link
#                              point at that repo's GitHub Release.
#                              release.yml uploads the files to a different
#                              repo only when PUBLIC_RELEASE_TOKEN is set.
#                              If the variable is empty or names this
#                              repository, that second upload is skipped.
#
# The app is not sandboxed: it spawns system ssh and a PTY. Entitlements are
# scripts/KingAgent.entitlements (empty). Bundle id is BUNDLE_ID below.
#
# Full packaging needs macOS and a full Xcode. On the GitHub macos-15 image
# that is Xcode 26.3 (the default Xcode.app is 16.4 and lacks glassEffect).
# --plan does not build. After signing, scripts/verify_packaged_app.sh checks
# the resource bundles and launches the app.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUNDLE_ID="com.thirking.KingAgent"
ENTITLEMENTS="$ROOT/scripts/KingAgent.entitlements"
PLAN_ONLY=0

SIGN_MODE="adhoc"
NOTARIZE="skip"
IDENTITY=""
FEED_URL=""
DOWNLOAD_URL=""

KEYCHAIN_PATH=""
SIGN_DIR=""
API_KEY_PATH=""
STAGE_DIR=""
ICON_SCRATCH=""

usage() {
  sed -n '2,53p' "$0" | sed 's/^# \{0,1\}//'
}

is_set() {
  local value="${1:-}"
  [[ -n "${value//[[:space:]]/}" ]]
}

cleanup() {
  status=$?
  if [[ -n "$KEYCHAIN_PATH" ]]; then
    security delete-keychain "$KEYCHAIN_PATH" >/dev/null 2>&1 || true
  fi
  if [[ -n "$SIGN_DIR" ]]; then
    rm -rf "$SIGN_DIR"
  fi
  if [[ -n "$API_KEY_PATH" ]]; then
    rm -f "$API_KEY_PATH"
  fi
  if [[ -n "$STAGE_DIR" ]]; then
    rm -rf "$STAGE_DIR"
  fi
  if [[ -n "$ICON_SCRATCH" ]]; then
    rm -rf "$ICON_SCRATCH"
  fi
  exit "$status"
}
trap cleanup EXIT

read_app_info() {
  local file="$ROOT/Sources/KingAgent/KingAgentApp.swift"
  VERSION="$(sed -n 's/^[[:space:]]*static let version = "\([^"]*\)".*/\1/p' "$file")"
  BUILD="$(sed -n 's/^[[:space:]]*static let build = "\([^"]*\)".*/\1/p' "$file")"
  if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "error: AppInfo.version must be MAJOR.MINOR.PATCH, found '${VERSION:-<empty>}'" >&2
    exit 1
  fi
  if [[ ! "$BUILD" =~ ^[0-9]+$ ]]; then
    echo "error: AppInfo.build must be an integer, found '${BUILD:-<empty>}'" >&2
    exit 1
  fi
  TAG="v${VERSION}"
}

check_release_tag() {
  if [[ -z "${RELEASE_TAG:-}" ]]; then
    return 0
  fi
  if [[ "$RELEASE_TAG" != "$TAG" ]]; then
    echo "error: tag ${RELEASE_TAG} does not match AppInfo.version ${VERSION} (expected ${TAG})." >&2
    echo "Update Sources/KingAgent/KingAgentApp.swift before tagging." >&2
    exit 1
  fi
}

decide_signing() {
  SIGN_MODE="adhoc"
  NOTARIZE="skip"

  local has_cert=0 has_pw=0 has_identity=0
  is_set "${APPLE_CERTIFICATE:-}" && has_cert=1
  is_set "${APPLE_CERTIFICATE_PASSWORD:-}" && has_pw=1
  is_set "${APPLE_SIGNING_IDENTITY:-}" && has_identity=1

  if [[ "$has_cert" -eq 1 && "$has_pw" -eq 1 ]]; then
    SIGN_MODE="developer-id"
  elif [[ "$has_cert" -eq 1 || "$has_pw" -eq 1 || "$has_identity" -eq 1 ]]; then
    echo "warning: Developer ID signing secrets are incomplete; using an ad-hoc signature." >&2
    echo "warning: set both APPLE_CERTIFICATE and APPLE_CERTIFICATE_PASSWORD to sign for distribution." >&2
  else
    echo "note: no Developer ID certificate configured; using an ad-hoc signature." >&2
  fi

  local api_key=0 api_id=0 api_issuer=0 api_complete=0
  is_set "${APPLE_API_KEY:-}" && api_key=1
  is_set "${APPLE_API_KEY_ID:-}" && api_id=1
  is_set "${APPLE_API_ISSUER:-}" && api_issuer=1
  if [[ "$api_key" -eq 1 && "$api_id" -eq 1 && "$api_issuer" -eq 1 ]]; then
    api_complete=1
  elif [[ "$api_key" -eq 1 || "$api_id" -eq 1 || "$api_issuer" -eq 1 ]]; then
    echo "warning: App Store Connect API notarization secrets are incomplete; skipping notarization." >&2
    echo "warning: need APPLE_API_KEY, APPLE_API_KEY_ID, and APPLE_API_ISSUER." >&2
  fi

  local apple_id=0 apple_pw=0 team=0 apple_complete=0
  is_set "${APPLE_ID:-}" && apple_id=1
  is_set "${APPLE_APP_SPECIFIC_PASSWORD:-}" && apple_pw=1
  is_set "${APPLE_TEAM_ID:-}" && team=1
  if [[ "$apple_id" -eq 1 && "$apple_pw" -eq 1 && "$team" -eq 1 ]]; then
    apple_complete=1
  elif [[ "$apple_id" -eq 1 || "$apple_pw" -eq 1 ]]; then
    echo "warning: Apple ID notarization secrets are incomplete; skipping that method." >&2
    echo "warning: need APPLE_ID, APPLE_APP_SPECIFIC_PASSWORD, and APPLE_TEAM_ID." >&2
  fi

  if [[ "$api_complete" -eq 1 ]]; then
    NOTARIZE="api"
  elif [[ "$apple_complete" -eq 1 ]]; then
    NOTARIZE="apple-id"
  fi

  if [[ "$NOTARIZE" != "skip" && "$SIGN_MODE" != "developer-id" ]]; then
    echo "warning: notarization needs a Developer ID signature; skipping notarization." >&2
    NOTARIZE="skip"
  fi

  if [[ "$SIGN_MODE" == "developer-id" && "$NOTARIZE" == "skip" ]]; then
    echo "note: Developer ID signing is configured; notarization secrets are not, so notarization will be skipped." >&2
  fi
}

trim_var() {
  local value="$1"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  printf '%s' "$value"
}

valid_https_url() {
  [[ "$1" =~ ^https://[^[:space:]]+$ ]]
}

# Resolve the public update URLs. A GitHub Release download without the
# current tag is a hard error because it would produce a broken appcast.
resolve_update_urls() {
  FEED_URL=""
  DOWNLOAD_URL=""

  local candidate repo
  candidate="$(trim_var "${UPDATE_DMG_URL:-}")"
  if is_set "$candidate"; then
    if valid_https_url "$candidate"; then
      DOWNLOAD_URL="$candidate"
    else
      echo "warning: UPDATE_DMG_URL is not an https URL; the appcast will omit it." >&2
    fi
  fi
  if [[ -z "$DOWNLOAD_URL" ]]; then
    candidate="$(trim_var "${UPDATE_DOWNLOAD_BASE_URL:-}")"
    candidate="${candidate%/}"
    if is_set "$candidate"; then
      if valid_https_url "$candidate"; then
        DOWNLOAD_URL="${candidate}/KingAgent-${VERSION}-macos.dmg"
      else
        echo "warning: UPDATE_DOWNLOAD_BASE_URL is not an https URL; ignoring it." >&2
      fi
    fi
  fi

  repo="$(trim_var "${PUBLIC_RELEASE_REPO:-}")"
  if is_set "$repo" && [[ ! "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    echo "warning: PUBLIC_RELEASE_REPO must look like owner/name; ignoring '${repo}'." >&2
    repo=""
  fi
  if [[ -z "$DOWNLOAD_URL" && -n "$repo" ]]; then
    DOWNLOAD_URL="https://github.com/${repo}/releases/download/${TAG}/KingAgent-${VERSION}-macos.dmg"
  fi
  local download_path="${DOWNLOAD_URL%%[?#]*}"
  local github_download='^https://([Ww][Ww][Ww]\.)?[Gg][Ii][Tt][Hh][Uu][Bb]\.[Cc][Oo][Mm](:[0-9]+)?/[^/]+/[^/]+/releases/download'
  if [[ "$download_path" =~ $github_download(/|$) && ! "$download_path" =~ $github_download/"$TAG"/[^/]+$ ]]; then
    echo "error: GitHub Release downloadURL must use /releases/download/${TAG}/ before the filename. Check UPDATE_DMG_URL or UPDATE_DOWNLOAD_BASE_URL." >&2
    exit 1
  fi

  candidate="$(trim_var "${UPDATE_FEED_URL:-}")"
  if is_set "$candidate"; then
    if valid_https_url "$candidate"; then
      FEED_URL="$candidate"
    else
      echo "warning: UPDATE_FEED_URL is not an https URL; it will not be written into Info.plist." >&2
    fi
  fi
  if [[ -z "$FEED_URL" && -n "$repo" ]]; then
    FEED_URL="https://github.com/${repo}/releases/latest/download/appcast.json"
  fi
}

print_plan() {
  echo "version=${VERSION}"
  echo "build=${BUILD}"
  echo "tag=${TAG}"
  echo "bundle_id=${BUNDLE_ID}"
  echo "sign=${SIGN_MODE}"
  echo "notarize=${NOTARIZE}"
  echo "update_feed=${FEED_URL:-not-configured}"
  echo "update_download=${DOWNLOAD_URL:-not-configured}"
}

select_xcode() {
  # GitHub's macos-15 image leaves /Applications/Xcode.app at Xcode 16.4.
  # glassEffect is only in the macOS 26 SDK, installed there as Xcode_26.3.app.
  # A machine without that side-by-side copy keeps using Xcode.app.
  if [[ -z "${DEVELOPER_DIR:-}" ]]; then
    if [[ -d /Applications/Xcode_26.3.app/Contents/Developer ]]; then
      export DEVELOPER_DIR=/Applications/Xcode_26.3.app/Contents/Developer
    elif [[ -d /Applications/Xcode.app/Contents/Developer ]]; then
      export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    fi
  fi
  if [[ -z "${DEVELOPER_DIR:-}" || ! -d "$DEVELOPER_DIR" ]]; then
    echo "error: full Xcode not found. Install Xcode 26.3 or set DEVELOPER_DIR." >&2
    exit 1
  fi
  case "$DEVELOPER_DIR" in
    *CommandLineTools*)
      echo "error: KingAgent needs the full Xcode toolchain, not Command Line Tools." >&2
      echo "Command Line Tools lack SwiftUIMacros, so SwiftUI will not compile." >&2
      exit 1
      ;;
  esac
}

build_release() {
  local swift_version
  swift_version="$(swift --version)"
  echo "Building release with ${swift_version%%$'\n'*}"
  swift build --configuration release
  BIN_DIR="$(swift build --configuration release --show-bin-path)"
  if [[ ! -x "$BIN_DIR/KingAgent" ]]; then
    echo "error: missing executable at $BIN_DIR/KingAgent" >&2
    ls -la "$BIN_DIR" >&2 || true
    exit 1
  fi
}

make_icon() {
  local source scratch iconset
  source="$ROOT/Sources/KingAgent/Resources/AppIcon.png"
  if [[ ! -f "$source" ]]; then
    echo "error: missing $source" >&2
    exit 1
  fi
  # iconutil only accepts a directory whose name ends in .iconset.
  # mktemp's suffix would turn "KingAgent.iconset.XXXX" into an invalid name.
  scratch="$(mktemp -d "${TMPDIR:-/tmp}/kingagent-icon.XXXXXX")"
  ICON_SCRATCH="$scratch"
  iconset="$scratch/KingAgent.iconset"
  mkdir -p "$iconset"

  render_icon() {
    local pixels="$1" filename="$2"
    sips -s format png -z "$pixels" "$pixels" "$source" --out "$iconset/$filename" >/dev/null
  }
  render_icon 16 icon_16x16.png
  render_icon 32 icon_16x16@2x.png
  render_icon 32 icon_32x32.png
  render_icon 64 icon_32x32@2x.png
  render_icon 128 icon_128x128.png
  render_icon 256 icon_128x128@2x.png
  render_icon 256 icon_256x256.png
  render_icon 512 icon_256x256@2x.png
  render_icon 512 icon_512x512.png
  render_icon 1024 icon_512x512@2x.png

  check_icon() {
    local filename="$1" expect="$2" path width height fmt alpha
    path="$iconset/$filename"
    if [[ ! -f "$path" ]]; then
      echo "error: iconset is missing $filename" >&2
      exit 1
    fi
    width="$(sips -g pixelWidth "$path" | awk '/pixelWidth/ { print $2 }')"
    height="$(sips -g pixelHeight "$path" | awk '/pixelHeight/ { print $2 }')"
    fmt="$(sips -g format "$path" | awk '/format:/ { print $2 }')"
    alpha="$(sips -g hasAlpha "$path" | awk '/hasAlpha/ { print $2 }')"
    if [[ "$width" != "$expect" || "$height" != "$expect" || "$fmt" != "png" || "$alpha" != "yes" ]]; then
      echo "error: $filename must be a ${expect}x${expect} PNG with alpha (got ${width}x${height} format=${fmt} alpha=${alpha})" >&2
      exit 1
    fi
  }
  check_icon icon_16x16.png 16
  check_icon icon_16x16@2x.png 32
  check_icon icon_32x32.png 32
  check_icon icon_32x32@2x.png 64
  check_icon icon_128x128.png 128
  check_icon icon_128x128@2x.png 256
  check_icon icon_256x256.png 256
  check_icon icon_256x256@2x.png 512
  check_icon icon_512x512.png 512
  check_icon icon_512x512@2x.png 1024

  case "$iconset" in
    *.iconset) ;;
    *)
      echo "error: iconutil input must end in .iconset: $iconset" >&2
      exit 1
      ;;
  esac
  iconutil -c icns "$iconset" -o "$APP/Contents/Resources/AppIcon.icns"
  rm -rf "$scratch"
  ICON_SCRATCH=""
}

write_info_plist() {
  # CFBundleIdentifier 是 UNUserNotificationCenter 用来归属通知的身份。
  # 本地通知没有 usage-description 键；没有这个 id 的 `swift run` 二进制发不了通知。
  local feed_keys=""
  if [[ -n "$FEED_URL" ]]; then
    feed_keys="$(python3 -c 'import sys; from xml.sax.saxutils import escape; print("\t<key>KAUpdateFeedURL</key>\n\t<string>%s</string>" % escape(sys.argv[1]))' "$FEED_URL")"
  fi
  cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleDisplayName</key>
	<string>KingAgent</string>
	<key>CFBundleExecutable</key>
	<string>KingAgent</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>CFBundleIdentifier</key>
	<string>${BUNDLE_ID}</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>KingAgent</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>${VERSION}</string>
	<key>CFBundleVersion</key>
	<string>${BUILD}</string>
	<key>LSApplicationCategoryType</key>
	<string>public.app-category.developer-tools</string>
	<key>LSMinimumSystemVersion</key>
	<string>15.0</string>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSPrincipalClass</key>
	<string>NSApplication</string>
${feed_keys}
</dict>
</plist>
EOF
  plutil -lint "$APP/Contents/Info.plist" >/dev/null
}

assemble_app() {
  DIST="$ROOT/dist"
  APP="$DIST/KingAgent.app"
  rm -rf "$APP"
  mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

  ditto "$BIN_DIR/KingAgent" "$APP/Contents/MacOS/KingAgent"
  chmod 755 "$APP/Contents/MacOS/KingAgent"

  local found_bundle=0
  local real_bin real_dir
  real_bin="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$BIN_DIR/KingAgent")"
  real_dir="$(dirname "$real_bin")"
  # A failing ditto exits. The function's own status is only "found" vs "absent",
  # so this conditional does not swallow a copy error.
  if copy_bundles_from "$BIN_DIR"; then
    found_bundle=1
  elif [[ "$real_dir" != "$BIN_DIR" ]] && copy_bundles_from "$real_dir"; then
    found_bundle=1
  fi
  if [[ "$found_bundle" -eq 0 ]]; then
    echo "error: SwiftPM did not emit a .bundle next to $BIN_DIR/KingAgent." >&2
    echo "The packaged app loads KingAgent_KingAgent.bundle and SwiftTerm_SwiftTerm.bundle from Contents/Resources." >&2
    echo "Do not put those bundles at the .app root: codesign --verify --strict rejects unsealed root contents," >&2
    echo "and the generated Bundle.module accessor is not used (it fatalErrors unless the bundle is at that root or the CI .build path)." >&2
    ls -la "$BIN_DIR" >&2 || true
    exit 1
  fi

  copy_dylibs_from "$BIN_DIR"
  if [[ "$real_dir" != "$BIN_DIR" ]]; then
    copy_dylibs_from "$real_dir"
  fi
  expose_swiftterm_shader

  write_info_plist
  make_icon
  echo "assembled $APP"
}

sign_path() {
  local target="$1"
  shift
  codesign --force "$@" --sign "$IDENTITY" "$target"
}

# SwiftTerm looks up "Shaders.metal" / "default.metallib" at the bundle's
# resource root (not in a subdirectory). `swift build` sometimes keeps the
# source path (Apple/Metal/Shaders.metal). Copy a nested file up so the
# packaged terminal can compile shaders without calling Bundle.module.
expose_swiftterm_shader() {
  local bundle="$APP/Contents/Resources/SwiftTerm_SwiftTerm.bundle"
  [[ -d "$bundle" ]] || return 0
  local dest_dir="$bundle"
  if [[ -d "$bundle/Contents/Resources" ]]; then
    dest_dir="$bundle/Contents/Resources"
  fi
  if [[ -f "$dest_dir/Shaders.metal" || -f "$dest_dir/default.metallib" ]]; then
    return 0
  fi
  local nested="" path
  while IFS= read -r path; do
    nested="$path"
    break
  done < <(find "$bundle" \( -name 'Shaders.metal' -o -name 'default.metallib' \))
  if [[ -z "$nested" ]]; then
    return 0
  fi
  ditto "$nested" "$dest_dir/$(basename "$nested")"
  echo "placed $(basename "$nested") at $(basename "$dest_dir") for SwiftTerm's resource lookup"
}

copy_bundles_from() {
  local dir="$1"
  local bundle
  local copied=0
  for bundle in "$dir"/*.bundle; do
    [[ -d "$bundle" ]] || continue
    # Contents/Resources, not next to Contents/. A root-level bundle makes
    # `codesign --verify --strict` fail with "unsealed contents present in
    # the bundle root". AppResources and SwiftTerm both look here.
    ditto "$bundle" "$APP/Contents/Resources/$(basename "$bundle")" || exit 1
    echo "bundled resource $(basename "$bundle")"
    copied=1
  done
  [[ "$copied" -eq 1 ]]
}

copy_dylibs_from() {
  local dir="$1"
  local lib
  for lib in "$dir"/*.dylib; do
    [[ -f "$lib" ]] || continue
    ditto "$lib" "$APP/Contents/MacOS/$(basename "$lib")" || exit 1
    echo "bundled library $(basename "$lib")"
  done
}

contains_macho() {
  local target="$1"
  local path kind
  if [[ -f "$target" ]]; then
    kind="$(file -b "$target")" || exit 1
    [[ "$kind" == Mach-O* ]]
    return
  fi
  while IFS= read -r path; do
    kind="$(file -b "$path")" || exit 1
    if [[ "$kind" == Mach-O* ]]; then
      return 0
    fi
  done < <(find "$target" -type f)
  return 1
}

sign_nested() {
  local target="$1"
  shift
  if codesign --force "$@" --sign "$IDENTITY" "$target"; then
    return 0
  fi
  if contains_macho "$target"; then
    echo "error: failed to sign nested executable code: $target" >&2
    exit 1
  fi
  echo "warning: skipped signing $(basename "$target") because it has no Mach-O and codesign rejected the bundle layout" >&2
}

sign_nested_contents() {
  local item
  for item in "$APP/Contents/Resources/"*.bundle "$APP/Contents/MacOS/"*.dylib; do
    [[ -e "$item" ]] || continue
    sign_nested "$item" "$@"
  done
}

sign_app() {
  if [[ "$SIGN_MODE" == "developer-id" ]]; then
    plutil -lint "$ENTITLEMENTS" >/dev/null
    import_certificate
    sign_nested_contents --timestamp
    sign_path "$APP" --options runtime --timestamp --entitlements "$ENTITLEMENTS"
    codesign --verify --deep --strict --verbose=2 "$APP"
    echo "signed with Developer ID: $IDENTITY"
  else
    IDENTITY="-"
    sign_nested_contents
    sign_path "$APP"
    codesign --verify --verbose=2 "$APP"
    echo "ad-hoc signed $APP"
  fi
}

import_certificate() {
  SIGN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/kingagent-sign.XXXXXX")"
  local cert_path="$SIGN_DIR/certificate.p12"
  KEYCHAIN_PATH="$SIGN_DIR/kingagent.keychain-db"
  local keychain_password
  keychain_password="$(openssl rand -base64 24)"

  printf '%s' "$APPLE_CERTIFICATE" | tr -d '[:space:]' | base64 --decode -o "$cert_path"
  local magic
  magic="$(od -An -t x1 -N 1 "$cert_path" | tr -d '[:space:]')"
  if [[ "$magic" != "30" ]]; then
    echo "error: APPLE_CERTIFICATE did not decode to a PKCS#12 file." >&2
    exit 1
  fi

  security create-keychain -p "$keychain_password" "$KEYCHAIN_PATH"
  security set-keychain-settings -lut 21600 "$KEYCHAIN_PATH"
  security unlock-keychain -p "$keychain_password" "$KEYCHAIN_PATH"
  security import "$cert_path" -k "$KEYCHAIN_PATH" -P "$APPLE_CERTIFICATE_PASSWORD" -T /usr/bin/codesign -T /usr/bin/security >/dev/null
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$keychain_password" "$KEYCHAIN_PATH" >/dev/null
  security list-keychains -d user -s "$KEYCHAIN_PATH" $(security list-keychains -d user | tr -d '"')

  if is_set "${APPLE_SIGNING_IDENTITY:-}"; then
    IDENTITY="$APPLE_SIGNING_IDENTITY"
  else
    IDENTITY="$(security find-identity -v -p codesigning "$KEYCHAIN_PATH" | sed -n 's/.*"\(Developer ID Application:.*\)"/\1/p')"
    IDENTITY="${IDENTITY%%$'\n'*}"
  fi
  if [[ -z "$IDENTITY" ]]; then
    echo "error: no Developer ID Application identity in APPLE_CERTIFICATE." >&2
    echo "Available code-signing identities:" >&2
    security find-identity -v -p codesigning "$KEYCHAIN_PATH" >&2 || true
    exit 1
  fi
  if ! security find-identity -v -p codesigning "$KEYCHAIN_PATH" | grep -F "$IDENTITY" >/dev/null; then
    echo "error: signing identity not found in the imported keychain: $IDENTITY" >&2
    exit 1
  fi
}

make_dmg() {
  DMG="$DIST/KingAgent-${VERSION}-macos.dmg"
  STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/kingagent-dmg.XXXXXX")"
  ditto "$APP" "$STAGE_DIR/KingAgent.app"
  ln -s /Applications "$STAGE_DIR/Applications"

  if [[ "$NOTARIZE" == "skip" ]]; then
    cat > "$STAGE_DIR/安装说明.txt" <<EOF
把 KingAgent.app 拖到「应用程序」文件夹。

这个安装包没有经过 Apple 公证。从浏览器或 GitHub Release 下载后，
Gatekeeper 可能提示「无法验证开发者」或「已损坏」。

确认文件来自可信来源后，可在访达里按住 Control 点按 KingAgent.app，
选择「打开」。也可以在拷贝到「应用程序」之后执行：

    xattr -dr com.apple.quarantine /Applications/KingAgent.app
EOF
  else
    cat > "$STAGE_DIR/安装说明.txt" <<EOF
把 KingAgent.app 拖到「应用程序」文件夹。

需要 macOS 15 或更高版本。
EOF
  fi

  rm -f "$DMG"
  local attempt
  for attempt in 1 2; do
    if hdiutil create -volname "KingAgent ${VERSION}" -srcfolder "$STAGE_DIR" -ov -format UDZO "$DMG"; then
      break
    fi
    if [[ "$attempt" -eq 2 ]]; then
      echo "error: hdiutil failed to create $DMG" >&2
      exit 1
    fi
    echo "warning: hdiutil failed, retrying" >&2
    sleep 2
  done

  if [[ "$SIGN_MODE" == "developer-id" ]]; then
    codesign --force --timestamp --sign "$IDENTITY" "$DMG"
    codesign --verify --verbose=2 "$DMG"
  fi
  rm -rf "$STAGE_DIR"
  STAGE_DIR=""
  echo "wrote $DMG"
}

submit_for_notarization() {
  echo "submitting $(basename "$DMG") to notarytool"
  if [[ "$NOTARIZE" == "api" ]]; then
    xcrun notarytool submit "$DMG" \
      --key "$API_KEY_PATH" \
      --key-id "$APPLE_API_KEY_ID" \
      --issuer "$APPLE_API_ISSUER" \
      --wait --timeout 30m
  else
    xcrun notarytool submit "$DMG" \
      --apple-id "$APPLE_ID" \
      --password "$APPLE_APP_SPECIFIC_PASSWORD" \
      --team-id "$APPLE_TEAM_ID" \
      --wait --timeout 30m
  fi
}

notarize_dmg() {
  [[ "$NOTARIZE" == "skip" ]] && return 0
  if [[ "$NOTARIZE" == "api" ]]; then
    API_KEY_PATH="$(mktemp "${TMPDIR:-/tmp}/kingagent-api-key.XXXXXX")"
    chmod 600 "$API_KEY_PATH"
    if [[ "$APPLE_API_KEY" == *"PRIVATE KEY"* ]]; then
      printf '%s\n' "$APPLE_API_KEY" > "$API_KEY_PATH"
    else
      printf '%s' "$APPLE_API_KEY" | tr -d '[:space:]' | base64 --decode -o "$API_KEY_PATH"
    fi
    if ! grep -q "PRIVATE KEY" "$API_KEY_PATH"; then
      echo "error: APPLE_API_KEY is neither a .p8 private key nor the base64 of one." >&2
      exit 1
    fi
  fi

  if ! submit_for_notarization; then
    echo "error: notarization failed. The log above includes the submission id;" >&2
    echo "error: notarytool log <id> with the same credentials shows Apple's rejection." >&2
    exit 1
  fi

  local attempt
  for attempt in 1 2 3 4 5; do
    if xcrun stapler staple "$DMG"; then
      xcrun stapler validate "$DMG"
      SIGN_MODE="notarized"
      echo "notarized and stapled $DMG"
      return 0
    fi
    echo "warning: stapler attempt ${attempt} failed; waiting for the ticket" >&2
    sleep 20
  done
  echo "error: notarization succeeded but stapling failed." >&2
  exit 1
}

write_metadata() {
  local sha hash
  sha="${GITHUB_SHA:-}"
  if [[ -z "$sha" ]]; then
    sha="$(git -C "$ROOT" rev-parse HEAD 2>/dev/null || printf 'unknown')"
  fi
  (cd "$DIST" && shasum -a 256 "$(basename "$DMG")") > "${DMG}.sha256"
  hash="$(awk '{print $1}' "${DMG}.sha256")"
  printf '%s\n' "$SIGN_MODE" > "$DIST/signing-mode.txt"

  local signing_text
  case "$SIGN_MODE" in
    notarized)
      signing_text="签名：Developer ID，已公证并装订票据。下载后可以直接打开。"
      ;;
    developer-id)
      signing_text="签名：Developer ID，尚未公证。Gatekeeper 仍可能拦截这次下载。"
      ;;
    *)
      signing_text="$(cat <<EOF
签名：临时签名（ad-hoc），未公证。

从浏览器或 GitHub Release 下载后，Gatekeeper 会拦截这个安装包。确认来源后，可以在访达里按住 Control 点按应用并选择「打开」，或在拷进「应用程序」后执行：

\`xattr -dr com.apple.quarantine /Applications/KingAgent.app\`
EOF
)"
      ;;
  esac

  cat > "$DIST/RELEASE_NOTES.md" <<EOF
KingAgent ${TAG}（build ${BUILD}）

macOS 15 及以上。打开磁盘映像，把 KingAgent.app 拖到「应用程序」。

## 这次改了什么

- 每个 Agent 使用自己的原生模型目录和启动参数。KingAgent 不再调用 Magpie CLI、请求 Magpie 网关、生成 Claude 设置，也不会在启动时注入 Magpie 路由。
- 所有 Agent 共用「权限」菜单，只留三档：监督、自动接受编辑、完全访问。「自动」已去掉；以前保存的「自动」会按自动接受编辑打开。
- Codex 的三档同时设置沙箱：监督为只读，自动接受编辑为 workspace-write 且网络保持打开，完全访问为 danger-full-access。Claude 和 Grok 只跟随这三档权限。
- 新对话仍默认完全访问。

## 安装

${signing_text}

SHA-256: \`${hash}\`
提交: \`${sha}\`
EOF

  echo "signing-mode: $SIGN_MODE"
  echo "dmg: $DMG"
  write_appcast "$hash"
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    {
      echo "## KingAgent ${TAG}"
      echo "- Signing: ${SIGN_MODE}"
      echo "- Installer: \`$(basename "$DMG")\`"
      echo "- SHA-256: \`${hash}\`"
      echo "- Update feed: \`${FEED_URL:-not configured}\`"
    } >> "$GITHUB_STEP_SUMMARY"
  fi
}

write_appcast() {
  local hash="$1"
  local notes="$DIST/RELEASE_NOTES.md"
  local dest="$DIST/appcast.json"
  python3 - "$dest" "$VERSION" "$BUILD" "$DOWNLOAD_URL" "$hash" "$notes" <<'PY'
import json
import sys
from datetime import datetime, timezone

dest, version, build, download, sha, notes_path = sys.argv[1:]
with open(notes_path, encoding="utf-8") as fh:
    notes = fh.read().strip()
document = {
    "version": 1,
    "items": [
        {
            "version": version,
            "build": build,
            "title": f"KingAgent {version}",
            "notes": notes,
            "downloadURL": download,
            "sha256": sha,
            "pubDate": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        }
    ],
}
with open(dest, "w", encoding="utf-8") as fh:
    json.dump(document, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
PY
  python3 -m json.tool "$dest" >/dev/null
  echo "appcast: $dest"
}

main() {
  case "${1:-}" in
    "") ;;
    --plan) PLAN_ONLY=1 ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "error: unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
  if [[ "$#" -gt 1 ]]; then
    echo "error: unexpected extra arguments" >&2
    exit 1
  fi

  read_app_info
  check_release_tag
  decide_signing
  resolve_update_urls
  if [[ "$PLAN_ONLY" -eq 1 ]]; then
    print_plan
    exit 0
  fi

  select_xcode
  build_release
  assemble_app
  sign_app
  "$ROOT/scripts/verify_packaged_app.sh" "$APP"
  make_dmg
  notarize_dmg
  write_metadata
}

main "$@"
