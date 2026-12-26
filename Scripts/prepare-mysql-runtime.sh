#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
test "$(uname -m)" = arm64 || { echo "MySQL SDK is pinned for Apple Silicon only" >&2; exit 1; }
name=mysql-8.4.3-macos14-arm64
sha=af1af43030ac66b73dc2d5dcf645a61cdf9e7cf5404cf04bdf8e194447b0f153
archive="$PWD/.build/runtime-src/$name.tar.gz"
mkdir -p .build/runtime-src .build/release-runtime
if [ ! -f "$archive" ]; then
    curl -fsSL --retry 3 "https://cdn.mysql.com/archives/mysql-8.4/$name.tar.gz" -o "$archive.part"
    mv "$archive.part" "$archive"
fi
printf '%s  %s\n' "$sha" "$archive" | shasum -a 256 -c - >&2
work=$(mktemp -d "$PWD/.build/release-runtime/mysql.XXXXXX")
trap 'find "$work" -depth -delete' EXIT
tar xzf "$archive" -C "$work" "$name/include" "$name/LICENSE" "$name/lib/libmysqlclient.24.dylib"
sdk="$work/$name"
lib="$sdk/lib/libmysqlclient.24.dylib"
codesign --verify --strict -R='anchor apple generic and certificate leaf[subject.OU] = "VB5E2TV963"' "$lib"
install_name_tool -change '@loader_path/../lib/libssl.3.dylib' '@loader_path/libssl.3.dylib' \
                  -change '@loader_path/../lib/libcrypto.3.dylib' '@loader_path/libcrypto.3.dylib' "$lib"
codesign --force --sign - "$lib"
ln -s libmysqlclient.24.dylib "$sdk/lib/libmysqlclient.dylib"
echo "MySQL client 8.4.3; arm64; archive SHA-256 $sha" > "$sdk/complete"
output="$PWD/.build/release-runtime/$name"
if [ -d "$output" ]; then mv "$output" "$work/previous"; fi
mv "$sdk" "$output"
printf '%s\n' "$output"
