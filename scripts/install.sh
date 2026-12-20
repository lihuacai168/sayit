#!/usr/bin/env bash
set -euo pipefail

# Zero-quarantine installer for SayIt.app (Apple Silicon macOS 15+)
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/lihuacai168/sayit/main/scripts/install.sh | sh
#   SAYIT_VERSION=v0.1.0 curl -fsSL https://raw.githubusercontent.com/lihuacai168/sayit/main/scripts/install.sh | sh

REPO="${SAYIT_REPO:-lihuacai168/sayit}"
VERSION="${SAYIT_VERSION:-latest}"
APP_NAME="SayIt.app"
DEST_DIR="/Applications"

if [[ "$(uname -s)" != "Darwin" || "$(uname -m)" != "arm64" ]]; then
    echo "Error: SayIt requires macOS on Apple Silicon (arm64)." >&2
    exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

if [[ "$VERSION" == "latest" ]]; then
    API_URL="https://api.github.com/repos/$REPO/releases/latest"
else
    API_URL="https://api.github.com/repos/$REPO/releases/tags/$VERSION"
fi

echo "==> Fetching release info from $REPO ($VERSION)..."
RELEASE_JSON="$(curl -fsSL "$API_URL")"

DOWNLOAD_URL="$(printf '%s\n' "$RELEASE_JSON" \
    | grep -o '"browser_download_url": *"[^"]*SayIt[^"]*\.zip"' \
    | head -n 1 \
    | cut -d'"' -f4)"

CHECKSUM_URL="$(printf '%s\n' "$RELEASE_JSON" \
    | grep -o '"browser_download_url": *"[^"]*SHA256SUMS\.txt"' \
    | head -n 1 \
    | cut -d'"' -f4 || true)"

if [[ -z "$DOWNLOAD_URL" ]]; then
    echo "Error: Could not find SayIt .zip asset in release ($VERSION) of $REPO." >&2
    exit 1
fi

ZIP_NAME="$(basename "$DOWNLOAD_URL")"
echo "==> Downloading $ZIP_NAME..."
curl -fL --progress-bar "$DOWNLOAD_URL" -o "$TMP_DIR/$ZIP_NAME"

if [[ -n "$CHECKSUM_URL" ]]; then
    echo "==> Verifying SHA-256 checksum..."
    curl -fsSL "$CHECKSUM_URL" -o "$TMP_DIR/SHA256SUMS.txt"
    EXPECTED="$(grep " $ZIP_NAME\$" "$TMP_DIR/SHA256SUMS.txt" | awk '{print $1}' || true)"
    if [[ -n "$EXPECTED" ]]; then
        ACTUAL="$(shasum -a 256 "$TMP_DIR/$ZIP_NAME" | awk '{print $1}')"
        if [[ "$ACTUAL" != "$EXPECTED" ]]; then
            echo "Error: SHA-256 mismatch! expected=$EXPECTED actual=$ACTUAL" >&2
            exit 1
        fi
        echo "    SHA-256 verified."
    fi
fi

echo "==> Installing to $DEST_DIR/$APP_NAME..."
pkill -x SayIt 2>/dev/null || true
ditto -xk "$TMP_DIR/$ZIP_NAME" "$TMP_DIR/extracted"
rm -rf "$DEST_DIR/$APP_NAME"
mv "$TMP_DIR/extracted/$APP_NAME" "$DEST_DIR/$APP_NAME"

# Ensure no quarantine attribute is attached
xattr -dr com.apple.quarantine "$DEST_DIR/$APP_NAME" 2>/dev/null || true

echo "==> Installed! Launching $APP_NAME..."
open "$DEST_DIR/$APP_NAME"
