#!/bin/sh

# Pinned, checksum-verified XcodeGen installer shared by PR CI and the Xcode
# Cloud post-clone hook (replaces the floating `brew install xcodegen`).
#
# Usage:  ci_scripts/install_xcodegen.sh <install-dir>
#
# Unpacks the whole release tree to <install-dir>; the binary is at
# <install-dir>/xcodegen/bin/xcodegen and needs its sibling
# share/xcodegen/SettingPresets, so put that `bin` directory on PATH rather
# than copying the binary elsewhere. Fails closed on any checksum mismatch.
#
# To bump: change both values below together. The digest is the SHA-256 of the
# `xcodegen.zip` release asset (GitHub shows it on the release page).

set -eu

XCODEGEN_VERSION="2.49.1"
XCODEGEN_SHA256="85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b"

if [ "$#" -ne 1 ] || [ -z "$1" ]; then
    echo "usage: $0 <install-dir>" >&2
    exit 64
fi

dest="$1"
mkdir -p "$dest"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

curl --fail --silent --show-error --location --retry 3 \
    --output "$work/xcodegen.zip" \
    "https://github.com/yonaskolb/XcodeGen/releases/download/${XCODEGEN_VERSION}/xcodegen.zip"

actual="$(shasum -a 256 "$work/xcodegen.zip" | awk '{print $1}')"
if [ "$actual" != "$XCODEGEN_SHA256" ]; then
    echo "xcodegen ${XCODEGEN_VERSION}: SHA-256 mismatch" >&2
    echo "  expected: ${XCODEGEN_SHA256}" >&2
    echo "  actual:   ${actual}" >&2
    exit 1
fi

unzip -q -o "$work/xcodegen.zip" -d "$dest"
echo "Installed xcodegen ${XCODEGEN_VERSION} to ${dest}/xcodegen/bin"
