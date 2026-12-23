#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/smartshrink_tests_XXXXXX")"
trap 'rm -rf "${OUT_DIR}"' EXIT

sed '/^@main$/d' "${ROOT_DIR}/SmartShrink.swift" > "${OUT_DIR}/SmartShrinkNoMain.swift"

echo "Compiling SmartShrink minimal test suite…"
swiftc -O -parse-as-library -D SMARTSHRINK_TESTS \
  -target arm64-apple-macosx14.0 \
  -framework SwiftUI \
  -framework AppKit \
  -framework ImageIO \
  -framework CoreGraphics \
  -framework CoreImage \
  -framework UniformTypeIdentifiers \
  -o "${OUT_DIR}/SmartShrinkTests" \
  "${OUT_DIR}/SmartShrinkNoMain.swift" \
  "${ROOT_DIR}/Tests/SmartShrinkTests.swift"

echo "Running SmartShrink tests…"
# Isolated temp + slot dir (SMARTSHRINK_TESTS) so tests never touch a running SmartShrink.app's slots
mkdir -p "${OUT_DIR}/tmp"
TMPDIR="${OUT_DIR}/tmp/" "${OUT_DIR}/SmartShrinkTests"
