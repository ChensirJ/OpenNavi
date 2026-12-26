#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
runtime=$(sh Scripts/build-libpq-runtime.sh)
mysql=$(sh Scripts/prepare-mysql-runtime.sh)
MYSQL_PREFIX="$mysql" WORKBENCH_RUNTIME="$runtime" sh Scripts/build-app.sh
app="$PWD/.build/release-app/OpenNavi.app"
sh Scripts/verify-bundled-runtime.sh "$app"
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Contents/Info.plist")
arch=$(lipo -archs "$app/Contents/MacOS/OpenNavi")
work=$(mktemp -d "$PWD/.build/package.XXXXXX")
trap 'find "$work" -depth -delete' EXIT
mkdir -p "$work/root/Applications" dist
ditto "$app" "$work/root/Applications/OpenNavi.app"
cat > "$work/components.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<array><dict>
    <key>RootRelativeBundlePath</key><string>Applications/OpenNavi.app</string>
    <key>BundleIsRelocatable</key><false/>
    <key>BundleIsVersionChecked</key><true/>
    <key>BundleHasStrictIdentifier</key><true/>
    <key>BundleOverwriteAction</key><string>upgrade</string>
</dict></array>
</plist>
PLIST
set --
if [ -n "${WORKBENCH_INSTALLER_SIGN_IDENTITY:-}" ]; then set -- --sign "$WORKBENCH_INSTALLER_SIGN_IDENTITY"; fi
name="OpenNavi-$version-macOS-$arch.pkg"
pkgbuild --root "$work/root" --install-location / --component-plist "$work/components.plist" \
    --identifier local.opennavi.pkg --version "$version" "$@" "$work/$name"
pkgutil --payload-files "$work/$name" | grep -F 'Applications/OpenNavi.app/Contents/Frameworks/libpq.5.dylib' >/dev/null
pkgutil --payload-files "$work/$name" | grep -F 'Applications/OpenNavi.app/Contents/Frameworks/libmysqlclient.24.dylib' >/dev/null
mv -f "$work/$name" "dist/$name"
(cd dist && shasum -a 256 "$name" > "$name.sha256")
printf '%s\n' "$PWD/dist/$name"
