#!/bin/sh
# install-cli.sh — install the camera-agent CLI from GitHub Releases.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/ctxinf/android-camera-agent/main/install-cli.sh | sh
#
# Environment:
#   CAMERA_AGENT_CLI_BASE  install from a device instead of GitHub,
#                          e.g. http://100.101.102.158:8080/cli
#                          (the app serves the CLI at /cli; set
#                          CAMERA_AGENT_USER / CAMERA_AGENT_PASS too
#                          when the device requires Basic Auth)
#   CAMERA_AGENT_VERSION   release version to install, e.g. v1.1.1 or 1.1.1
#                          (default: latest release; the CLI ships in the
#                          same release and version as the app)
#   CAMERA_AGENT_REPO      GitHub repo "owner/name" (default: ctxinf/android-camera-agent)
#   INSTALL_DIR            install directory (default: $HOME/.local/bin)
#   GITHUB_TOKEN/GH_TOKEN  optional GitHub token for the API calls; raises
#                          the rate limit (useful behind shared IPs / in CI)
set -eu

REPO="${CAMERA_AGENT_REPO:-ctxinf/android-camera-agent}"
API_BASE="${CAMERA_AGENT_API_BASE:-https://api.github.com/repos/$REPO}"
TOKEN="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
INSTALL_DIR="${INSTALL_DIR:-$HOME/.local/bin}"
RELEASES_PAGE="https://github.com/$REPO/releases"

say() { printf '%s\n' "$*"; }
die() { printf 'install-cli: error: %s\n' "$*" >&2; exit 1; }

# --- detect platform ---------------------------------------------------------
os_raw="$(uname -s)"
case "$os_raw" in
  Linux) os="linux" ;;
  Darwin) os="macos" ;;
  MINGW*|MSYS*|CYGWIN*) os="windows" ;;
  *) die "unsupported OS '$os_raw'. Download manually: $RELEASES_PAGE" ;;
esac

arch_raw="$(uname -m)"
case "$arch_raw" in
  x86_64|amd64) arch="x86_64" ;;
  aarch64|arm64) arch="aarch64" ;;
  *) die "unsupported architecture '$arch_raw'. Download manually: $RELEASES_PAGE" ;;
esac

if [ "$os" = "windows" ]; then
  [ "$arch" = "x86_64" ] || die "no Windows build for $arch. Download manually: $RELEASES_PAGE"
  asset="camera-agent-cli-windows-x86_64.zip"
  asset_legacy="camera-agent-windows-x86_64.zip"
  bin_name="camera-agent.exe"
else
  asset="camera-agent-cli-$os-$arch.tar.gz"
  asset_legacy="camera-agent-$os-$arch.tar.gz"
  bin_name="camera-agent"
fi
say "Platform: $os/$arch -> $asset"

# --- download helper ---------------------------------------------------------
fetch() { # fetch <url> <dest>
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL -o "$2" "$1"
  elif command -v wget >/dev/null 2>&1; then
    wget -q -O "$2" "$1"
  else
    die "need curl or wget to download"
  fi
}
fetch_stdout() { # fetch_stdout <url>
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL "$1"
  elif command -v wget >/dev/null 2>&1; then
    wget -q -O - "$1"
  else
    die "need curl or wget to download"
  fi
}
fetch_api() { # fetch_api <url> — like fetch_stdout, with the token if set
  if command -v curl >/dev/null 2>&1; then
    if [ -n "$TOKEN" ]; then
      curl -fsSL -H "Authorization: Bearer $TOKEN" "$1"
    else
      curl -fsSL "$1"
    fi
  elif command -v wget >/dev/null 2>&1; then
    if [ -n "$TOKEN" ]; then
      wget -q --header="Authorization: Bearer $TOKEN" -O - "$1"
    else
      wget -q -O - "$1"
    fi
  else
    die "need curl or wget to download"
  fi
}

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT INT TERM

# --- device mode: download from the phone's own /cli page ---------------------
if [ -n "${CAMERA_AGENT_CLI_BASE:-}" ]; then
  base="$(printf '%s' "$CAMERA_AGENT_CLI_BASE" | sed 's:/*$::')"
  say "Installing camera-agent from device $base ..."
  fetch_device() { # fetch_device <url> <dest>
    if command -v curl >/dev/null 2>&1; then
      if [ -n "${CAMERA_AGENT_USER:-}" ]; then
        curl -fsSL -u "$CAMERA_AGENT_USER:${CAMERA_AGENT_PASS:-}" -o "$2" "$1"
      else
        curl -fsSL -o "$2" "$1"
      fi
    elif command -v wget >/dev/null 2>&1; then
      if [ -n "${CAMERA_AGENT_USER:-}" ]; then
        wget -q --user="$CAMERA_AGENT_USER" --password="${CAMERA_AGENT_PASS:-}" -O "$2" "$1"
      else
        wget -q -O "$2" "$1"
      fi
    else
      die "need curl or wget to download"
    fi
  }
  say "Downloading $base/$asset"
  fetch_device "$base/$asset" "$tmp/$asset" || die "download failed: $base/$asset"
  fetch_device "$base/SHA256SUMS.txt" "$tmp/SHA256SUMS.txt" || die "download failed: $base/SHA256SUMS.txt"
  # fall through to verify + extract + install below
else

# --- resolve release tag -----------------------------------------------------
if [ -n "${CAMERA_AGENT_VERSION:-}" ]; then
  tag="$CAMERA_AGENT_VERSION"
  case "$tag" in
    cli-v*) tag="v${tag#cli-v}" ;;
    v*) ;;
    *) tag="v$tag" ;;
  esac
else
  say "Looking up the latest release in $REPO ..."
  list_json="$tmp/releases.json"
  fetch_api "$API_BASE/releases" > "$list_json" || die "could not query $API_BASE/releases"
  # First v<digit> tag in the list (newest first); app and CLI share
  # one release line, so this is also the latest CLI release.
  tag="$(grep -o '"tag_name"[[:space:]]*:[[:space:]]*"v[0-9][^"]*"' "$list_json" | head -n 1 | sed 's/.*"\([^"]*\)"$/\1/')"
  [ -n "$tag" ] || die "no v* release found in $REPO"
fi
say "Version: $tag"

rel_json="$tmp/release.json"
fetch_api "$API_BASE/releases/tags/$tag" > "$rel_json" || die "release $tag not found"

asset_url="$(grep -o '"browser_download_url"[[:space:]]*:[[:space:]]*"[^"]*'"$asset"'"' "$rel_json" | head -n 1 | sed 's/.*"\(http[^"]*\)"$/\1/')"
if [ -z "$asset_url" ]; then
  # Releases before v1.1.3 used camera-agent-<platform> asset names.
  asset_url="$(grep -o '"browser_download_url"[[:space:]]*:[[:space:]]*"[^"]*'"$asset_legacy"'"' "$rel_json" | head -n 1 | sed 's/.*"\(http[^"]*\)"$/\1/')"
  [ -n "$asset_url" ] && asset="$asset_legacy"
fi
[ -n "$asset_url" ] || die "asset $asset not found in release $tag. See $RELEASES_PAGE"
sums_url="$(grep -o '"browser_download_url"[[:space:]]*:[[:space:]]*"[^"]*SHA256SUMS.txt"' "$rel_json" | head -n 1 | sed 's/.*"\(http[^"]*\)"$/\1/')"
[ -n "$sums_url" ] || die "SHA256SUMS.txt not found in release $tag"

# --- download + verify -------------------------------------------------------
say "Downloading $asset_url"
fetch "$asset_url" "$tmp/$asset" || die "download failed: $asset_url"
fetch "$sums_url" "$tmp/SHA256SUMS.txt" || die "download failed: $sums_url"
fi

expected="$(grep " $asset\$" "$tmp/SHA256SUMS.txt" | awk '{print $1}')"
[ -n "$expected" ] || die "no checksum entry for $asset in SHA256SUMS.txt"
if command -v sha256sum >/dev/null 2>&1; then
  actual="$(sha256sum "$tmp/$asset" | awk '{print $1}')"
elif command -v shasum >/dev/null 2>&1; then
  actual="$(shasum -a 256 "$tmp/$asset" | awk '{print $1}')"
else
  die "need sha256sum or shasum to verify the download"
fi
[ "$actual" = "$expected" ] || die "checksum mismatch for $asset (expected $expected, got $actual)"
say "Checksum OK"

# --- extract + install -------------------------------------------------------
mkdir -p "$tmp/extract"
case "$asset" in
  *.tar.gz)
    command -v tar >/dev/null 2>&1 || die "need tar to extract $asset"
    tar -xzf "$tmp/$asset" -C "$tmp/extract"
    ;;
  *.zip)
    command -v unzip >/dev/null 2>&1 || die "need unzip to extract $asset"
    unzip -q "$tmp/$asset" -d "$tmp/extract"
    ;;
esac
[ -f "$tmp/extract/$bin_name" ] || die "$bin_name not found inside $asset"

mkdir -p "$INSTALL_DIR"
cp "$tmp/extract/$bin_name" "$INSTALL_DIR/$bin_name"
chmod +x "$INSTALL_DIR/$bin_name"
say "Installed: $INSTALL_DIR/$bin_name"

# --- self-check --------------------------------------------------------------
version_out="$("$INSTALL_DIR/$bin_name" version)" || die "installed binary failed to run"
say "Self-check: $version_out"

case ":$PATH:" in
  *":$INSTALL_DIR:"*) ;;
  *)
    say ""
    say "Note: $INSTALL_DIR is not on your PATH. Add it with:"
    say "  export PATH=\"$INSTALL_DIR:\$PATH\""
    ;;
esac
say "Done. Start with: camera-agent guide"
