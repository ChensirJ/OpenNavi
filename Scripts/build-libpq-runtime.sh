#!/bin/sh
# Build a relocatable release runtime without reusing Homebrew libraries.
set -eu
cd "$(dirname "$0")/.."

postgres=17.12
openssl=3.5.10
minimum=14.0
arch=$(uname -m)
case "$arch" in
    arm64) ssl_target=darwin64-arm64-cc ;;
    x86_64) ssl_target=darwin64-x86_64-cc ;;
    *) printf '%s\n' "Unsupported architecture: $arch" >&2; exit 1 ;;
esac
final="$PWD/.build/release-runtime/$arch-macos$minimum-pg$postgres-ssl$openssl"
if [ -f "$final/complete" ]; then printf '%s\n' "$final"; exit 0; fi
mkdir -p "$(dirname "$final")"
work=$(mktemp -d "$(dirname "$final")/build.XXXXXX")
trap 'find "$work" -depth -delete' EXIT
output="$work/output"
mkdir -p "$output/include" "$output/lib" "$output/licenses"

fetch() {
    curl --fail --silent --show-error --location --retry 3 "$1" -o "$work/$2"
    (cd "$work" && printf '%s  %s\n' "$3" "$2" | shasum -a 256 -c -) >&2
}

fetch "https://github.com/openssl/openssl/releases/download/openssl-$openssl/openssl-$openssl.tar.gz" \
    "openssl-$openssl.tar.gz" 809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
fetch "https://ftp.postgresql.org/pub/source/v$postgres/postgresql-$postgres.tar.bz2" \
    "postgresql-$postgres.tar.bz2" 9cf136a703d8ee2f83465c43be4e9e8e7930c82b0bfba13be7e2537be769ac55
tar -xzf "$work/openssl-$openssl.tar.gz" -C "$work"
tar -xjf "$work/postgresql-$postgres.tar.bz2" -C "$work"

export MACOSX_DEPLOYMENT_TARGET=$minimum
export CC=$(xcrun --find clang)
export SDKROOT=$(xcrun --sdk macosx --show-sdk-path)
export CFLAGS="-O2 -isysroot $SDKROOT -mmacosx-version-min=$minimum"
export LDFLAGS="-isysroot $SDKROOT -mmacosx-version-min=$minimum"
jobs=${WORKBENCH_BUILD_JOBS:-6}
(
    cd "$work/openssl-$openssl"
    /usr/bin/perl ./Configure "$ssl_target" shared no-tests no-legacy no-engine no-module \
        --prefix="$work/ssl" --openssldir=/etc/ssl --libdir=lib
    /usr/bin/make -j "$jobs" build_libs
    /usr/bin/make install_dev
) > "$work/openssl.log" 2>&1 || { tail -100 "$work/openssl.log" >&2; exit 1; }
cp "$work/openssl-$openssl/LICENSE.txt" "$output/licenses/OpenSSL.txt"
if [ -f "$work/openssl-$openssl/NOTICE" ]; then cp "$work/openssl-$openssl/NOTICE" "$output/licenses/OpenSSL-NOTICE.txt"; fi

(
    cd "$work/postgresql-$postgres"
    CPPFLAGS="-I$work/ssl/include" LDFLAGS="-L$work/ssl/lib $LDFLAGS" \
        ./configure --prefix="$work/pg" --with-ssl=openssl --without-icu --without-readline --without-zlib \
          --without-gssapi --without-ldap --without-libxml --without-libxslt --disable-nls
    /usr/bin/make -j "$jobs" -C src/interfaces/libpq all
    /usr/bin/make -C src/include install
    /usr/bin/make -C src/interfaces/libpq install
) > "$work/postgres.log" 2>&1 || { tail -100 "$work/postgres.log" >&2; exit 1; }
cp "$work/postgresql-$postgres/COPYRIGHT" "$output/licenses/PostgreSQL.txt"

for header in libpq-fe.h postgres_ext.h pg_config_ext.h; do cp "$work/pg/include/$header" "$output/include/$header"; done
cp "$work/pg/lib/libpq.5.dylib" "$output/lib/libpq.5.dylib"
cp "$work/ssl/lib/libssl.3.dylib" "$output/lib/libssl.3.dylib"
cp "$work/ssl/lib/libcrypto.3.dylib" "$output/lib/libcrypto.3.dylib"
ln -s libpq.5.dylib "$output/lib/libpq.dylib"
for library in libpq.5.dylib libssl.3.dylib libcrypto.3.dylib; do
    file="$output/lib/$library"
    install_name_tool -id "@rpath/$library" "$file"
    otool -L "$file" | awk 'NR>2 {print $1}' | while IFS= read -r dependency; do
        case "$dependency" in
            */libssl.3.dylib|*/libcrypto.3.dylib)
                install_name_tool -change "$dependency" "@loader_path/${dependency##*/}" "$file" ;;
            /usr/lib/*|/System/Library/*) ;;
            *) printf '%s\n' "Unexpected runtime dependency: $library -> $dependency" >&2; exit 1 ;;
        esac
    done
done
printf '%s\n' "PostgreSQL libpq $postgres; OpenSSL $openssl; $arch; macOS $minimum" > "$output/complete"
if [ ! -f "$final/complete" ]; then mv "$output" "$final"; fi
printf '%s\n' "$final"
