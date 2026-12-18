#!/bin/bash
# Builds the blink-bashkit Rust shim into a static xcframework for iOS:
#   BashShell/build/blink-bashkit.xcframework
#     ios-arm64/                     device slice (aarch64-apple-ios)
#     ios-arm64_x86_64-simulator/    simulator slice (aarch64-apple-ios-sim + x86_64-apple-ios)
#
# Requires macOS with Xcode and rustup/cargo. On Linux run `cargo test
# --manifest-path BashShell/blink-bashkit/Cargo.toml` instead.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MANIFEST="$ROOT/BashShell/blink-bashkit/Cargo.toml"
TARGET_DIR="$ROOT/BashShell/blink-bashkit/target"
BUILD_DIR="$ROOT/BashShell/build"
OUT="$BUILD_DIR/blink-bashkit.xcframework"

DEVICE_TARGET="aarch64-apple-ios"
SIM_TARGETS=("aarch64-apple-ios-sim" "x86_64-apple-ios")

if [ "$(uname -s)" != "Darwin" ]; then
  echo "error: build-bashkit.sh must run on macOS with Xcode (detected $(uname -s))." >&2
  echo "       Linux dev lane: cargo test --manifest-path BashShell/blink-bashkit/Cargo.toml" >&2
  exit 1
fi

for tool in cargo rustup xcodebuild lipo xcrun; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "error: required tool '$tool' not found in PATH" >&2
    exit 1
  fi
done

if ! xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
  echo "error: iphoneos SDK not available; install Xcode and select it with xcode-select" >&2
  exit 1
fi

for target in "$DEVICE_TARGET" "${SIM_TARGETS[@]}"; do
  if rustup target list --installed | grep -qx "$target"; then
    echo "==> Rust target $target already installed"
  else
    echo "==> Adding Rust target $target"
    rustup target add "$target"
  fi
done

for target in "$DEVICE_TARGET" "${SIM_TARGETS[@]}"; do
  echo "==> cargo build --release --locked --target $target"
  cargo build --release --locked --target "$target" --manifest-path "$MANIFEST"
done

DEVICE_LIB="$TARGET_DIR/$DEVICE_TARGET/release/libblink_bashkit.a"
SIM_LIBS=()
for target in "${SIM_TARGETS[@]}"; do
  SIM_LIBS+=("$TARGET_DIR/$target/release/libblink_bashkit.a")
done

for lib in "$DEVICE_LIB" "${SIM_LIBS[@]}"; do
  if [ ! -f "$lib" ]; then
    echo "error: expected static library not found: $lib" >&2
    exit 1
  fi
done

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/blink-bashkit.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

SIM_FAT_LIB="$TMP_DIR/libblink_bashkit_sim.a"
echo "==> lipo simulator slices -> $SIM_FAT_LIB"
lipo -create "${SIM_LIBS[@]}" -output "$SIM_FAT_LIB"

mkdir -p "$BUILD_DIR"
rm -rf "$OUT"
echo "==> xcodebuild -create-xcframework -> $OUT"
xcodebuild -create-xcframework \
  -library "$DEVICE_LIB" \
  -library "$SIM_FAT_LIB" \
  -output "$OUT"

echo "==> built $OUT"
find "$OUT" -maxdepth 3 -type f | sort
