#!/bin/bash
# Invoked only by an explicitly enabled iPhoneOS shell build. No toolchain
# installation, binary download, or tunnel startup happens here.
set -euo pipefail
source_dir=$1
artifact_dir=$2
config=$3
export SDKROOT
SDKROOT=$(xcrun --sdk iphoneos --show-sdk-path)
export IPHONEOS_DEPLOYMENT_TARGET=26.0
export CARGO_BUILD_JOBS=${CARGO_BUILD_JOBS:-2}
mkdir -p "$artifact_dir"
cargo rustc --locked --release --target aarch64-apple-ios --target-dir "$artifact_dir" \
  --manifest-path "$source_dir/Cargo.toml" --lib -- --print native-static-libs \
  > "$artifact_dir/build.log" 2>&1 || { tail -20 "$artifact_dir/build.log" >&2; exit 1; }
archive="$artifact_dir/aarch64-apple-ios/release/libnx_game_tunnel.a"
[ -s "$archive" ]
flags=$(sed -n 's/^note: native-static-libs: //p' "$artifact_dir/build.log" | tail -1)
[ -n "$flags" ]
{
  printf 'SWIFT_INCLUDE_PATHS = $(inherited) "%s/include"\n' "$source_dir"
  printf 'OTHER_LDFLAGS = $(inherited) "%s" %s\n' "$archive" "$flags"
} >> "$config"
