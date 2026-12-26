#!/bin/sh
# Run the database suite against the actual libraries extracted from the installer.
set -eu
cd "$(dirname "$0")/.."
. Scripts/version.sh
temp=$(mktemp -d)
trap 'find "$temp" -depth -delete' EXIT
pkgutil --expand-full "dist/OpenNavi-$OPENNAVI_VERSION-macOS-$(uname -m).pkg" "$temp/expanded"
app=$(find "$temp/expanded" -type d -path '*/Applications/OpenNavi.app' -print -quit)
test -n "$app"
sh Scripts/verify-bundled-runtime.sh "$app"
mkdir -p "$temp/sdk/include" "$temp/sdk/lib"
cp "$app/Contents/Frameworks/"*.dylib "$temp/sdk/lib/"
ln -s libmysqlclient.24.dylib "$temp/sdk/lib/libmysqlclient.dylib"
ln -s libpq.5.dylib "$temp/sdk/lib/libpq.dylib"
pg=$(sh Scripts/build-libpq-runtime.sh)
cp "$pg/include/"*.h "$temp/sdk/include/"
ln -s "$PWD/.build/release-runtime/mysql-8.4.3-macos14-arm64/include" "$temp/sdk/include/mysql"
export MYSQL_PREFIX="$temp/sdk" LIBPQ_PREFIX="$temp/sdk" OPENNAVI_FULL_TEST=1
sh Scripts/test-isolated.sh
