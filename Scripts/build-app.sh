#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
. Scripts/version.sh
runtime=${WORKBENCH_RUNTIME:-}
identity=${WORKBENCH_APP_SIGN_IDENTITY:--}
app="$PWD/.build/OpenNavi.app"
if [ -n "$runtime" ]; then
    LIBPQ_PREFIX=$runtime
    app="$PWD/.build/release-app/OpenNavi.app"
    # An unrelated Homebrew pkg-config entry must not override the pinned SDK.
    export PKG_CONFIG_PATH=
    : "${MYSQL_PREFIX:?A pinned MySQL release SDK is required}"
    export PKG_CONFIG_LIBDIR="$runtime/lib/pkgconfig:$MYSQL_PREFIX/lib/pkgconfig"
fi
if [ -z "${LIBPQ_PREFIX:-}" ] && command -v brew >/dev/null 2>&1; then
    LIBPQ_PREFIX=$(brew --prefix libpq)
fi
if [ -z "${MYSQL_PREFIX:-}" ] && command -v brew >/dev/null 2>&1; then
    MYSQL_PREFIX=$(brew --prefix mysql-client 2>/dev/null || true)
fi
if [ -n "${LIBPQ_PREFIX:-}" ] && [ -n "${MYSQL_PREFIX:-}" ] && [ -z "$runtime" ]; then
    export PKG_CONFIG_PATH="$LIBPQ_PREFIX/lib/pkgconfig:$MYSQL_PREFIX/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
fi
if [ -n "${LIBPQ_PREFIX:-}" ]; then
    set -- -Xcc "-I$LIBPQ_PREFIX/include" -Xlinker "-L$LIBPQ_PREFIX/lib"
fi
if [ -n "${MYSQL_PREFIX:-}" ]; then
    mysql_include="$MYSQL_PREFIX/include/mysql"
    if [ -f "$MYSQL_PREFIX/include/mysql.h" ]; then mysql_include="$MYSQL_PREFIX/include"; fi
    set -- "$@" -Xcc "-I$mysql_include" -Xlinker "-L$MYSQL_PREFIX/lib"
fi
if [ -n "$runtime" ]; then
    set -- "$@" --scratch-path "$PWD/.build/release-swift" -Xlinker -rpath -Xlinker '@executable_path/../Frameworks'
fi
swift build -c release "$@"
bin_dir=$(swift build -c release --show-bin-path "$@")
if [ -n "$runtime" ] && [ -d "$app" ]; then
    previous=$(mktemp -d "$PWD/.build/release-app/previous.XXXXXX")
    mv "$app" "$previous/"
fi
mkdir -p "$app/Contents/MacOS"
cp "$bin_dir/OpenNavi" "$app/Contents/MacOS/OpenNavi"
icon_dir="$PWD/.build/OpenNavi.iconset"
rm -rf "$icon_dir" "$app/Contents/Resources/OpenNavi.icns"
mkdir -p "$icon_dir" "$app/Contents/Resources"
swift Scripts/make-icon.swift "$icon_dir/icon_512x512@2x.png"
sips -z 16 16 "$icon_dir/icon_512x512@2x.png" --out "$icon_dir/icon_16x16.png" >/dev/null
sips -z 32 32 "$icon_dir/icon_512x512@2x.png" --out "$icon_dir/icon_16x16@2x.png" >/dev/null
sips -z 32 32 "$icon_dir/icon_512x512@2x.png" --out "$icon_dir/icon_32x32.png" >/dev/null
sips -z 64 64 "$icon_dir/icon_512x512@2x.png" --out "$icon_dir/icon_32x32@2x.png" >/dev/null
sips -z 128 128 "$icon_dir/icon_512x512@2x.png" --out "$icon_dir/icon_128x128.png" >/dev/null
sips -z 256 256 "$icon_dir/icon_512x512@2x.png" --out "$icon_dir/icon_128x128@2x.png" >/dev/null
sips -z 256 256 "$icon_dir/icon_512x512@2x.png" --out "$icon_dir/icon_256x256.png" >/dev/null
sips -z 512 512 "$icon_dir/icon_512x512@2x.png" --out "$icon_dir/icon_256x256@2x.png" >/dev/null
cp "$icon_dir/icon_512x512@2x.png" "$icon_dir/icon_512x512.png"
iconutil -c icns "$icon_dir" -o "$app/Contents/Resources/OpenNavi.icns"
if [ -n "$runtime" ]; then
    mkdir -p "$app/Contents/Frameworks" "$app/Contents/Resources/Licenses"
    for library in libpq.5.dylib libssl.3.dylib libcrypto.3.dylib; do
        cp "$runtime/lib/$library" "$app/Contents/Frameworks/$library"
    done
    cp "$runtime"/licenses/*.txt "$app/Contents/Resources/Licenses/"
    cp "$runtime/complete" "$app/Contents/Resources/RuntimeVersions.txt"
    cp "$MYSQL_PREFIX/lib/libmysqlclient.24.dylib" "$app/Contents/Frameworks/"
    cp "$MYSQL_PREFIX/LICENSE" "$app/Contents/Resources/Licenses/MySQL.txt"
    cat "$MYSQL_PREFIX/complete" >> "$app/Contents/Resources/RuntimeVersions.txt"
    # Recent toolchains inject their own Swift search directory. Only the system
    # Swift runtime and paths relative to this bundle belong in a release app.
    binary="$app/Contents/MacOS/OpenNavi"
    otool -l "$binary" | awk '/cmd LC_RPATH/{flag=1; next} flag && $1=="path"{ sub(/^ *path /, ""); sub(/ \(offset.*$/, ""); print; flag=0 }' |
        while IFS= read -r search_path; do
            case "$search_path" in
                /Library/Developer/*|*.app/Contents/Developer/*|*/Metal.xctoolchain/usr/lib/swift*/macosx) install_name_tool -delete_rpath "$search_path" "$binary" ;;
            esac
        done
fi
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>local.opennavi</string>
    <key>CFBundleExecutable</key><string>OpenNavi</string>
    <key>CFBundleName</key><string>OpenNavi</string>
    <key>CFBundleDisplayName</key><string>OpenNavi</string>
    <key>CFBundleDevelopmentRegion</key><string>zh-Hans</string>
    <key>CFBundleLocalizations</key><array><string>zh-Hans</string></array>
    <key>CFBundleIconFile</key><string>OpenNavi.icns</string>
    <key>CFBundleIconName</key><string>OpenNavi</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$OPENNAVI_VERSION</string>
    <key>CFBundleVersion</key><string>$OPENNAVI_BUILD</string>
    <key>LSMinimumSystemVersion</key><string>$OPENNAVI_MIN_MACOS</string>
</dict>
</plist>
PLIST
if [ "$identity" = - ]; then set -- --sign -; else set -- --sign "$identity" --timestamp --options runtime; fi
if [ -n "$runtime" ]; then
    for library in libcrypto.3.dylib libssl.3.dylib libpq.5.dylib libmysqlclient.24.dylib; do
        codesign --force "$@" "$app/Contents/Frameworks/$library"
    done
fi
codesign --force "$@" "$app"
codesign --verify --deep --strict "$app"
printf '%s\n' "$app"
