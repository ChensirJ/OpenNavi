#!/bin/sh
set -eu
app=$1
bin="$app/Contents/MacOS/OpenNavi"
frameworks="$app/Contents/Frameworks"
codesign --verify --deep --strict "$app"
declared=$(/usr/libexec/PlistBuddy -c 'Print LSMinimumSystemVersion' "$app/Contents/Info.plist")
archs=$(lipo -archs "$bin")
otool -L "$bin" | grep -F '@rpath/libpq.5.dylib' >/dev/null
otool -l "$bin" | grep -F 'path @executable_path/../Frameworks' >/dev/null

otool -L "$bin" | grep -E '@rpath/libmysqlclient[.].*dylib' >/dev/null
for file in "$bin" "$frameworks"/*.dylib; do
    test "$(lipo -archs "$file")" = "$archs"
    xcrun vtool -show-build "$file" | awk -v file="$file" -v required="$declared" '
        $1=="minos" { split($2,actual,"."); split(required,minimum,"."); seen++;
            if (actual[1]+0 > minimum[1]+0 || (actual[1]==minimum[1] && actual[2]+0 > minimum[2]+0)) { print file ": minos " $2 " exceeds " required > "/dev/stderr"; exit 1 } }
        END { if (!seen) exit 1 }'
    otool -l "$file" | awk '/cmd LC_RPATH/{flag=1; next} flag && $1=="path"{ print $2; flag=0 }' | while IFS= read -r path; do
        case "$path" in
            @executable_path/*|@loader_path/*|/usr/lib/swift) ;;
            *) printf '%s\n' "Unexpected rpath in $file: $path" >&2; exit 1 ;;
        esac
    done
    otool -L "$file" | awk 'NR>1 {print $1}' | while IFS= read -r path; do
        case "$path" in
            /usr/lib/*|/System/Library/*) ;;
            @loader_path/*|@rpath/*)
                # Swift runtime install names are furnished by macOS, never by Homebrew.
                case "$path" in
                    @rpath/libswift*.dylib) ;;
                    *) test -f "$frameworks/${path##*/}" || { printf '%s\n' "Unbundled dependency: $path" >&2; exit 1; } ;;
                esac ;;
            *) printf '%s\n' "External dependency: $file -> $path" >&2; exit 1 ;;
        esac
    done
    printf '%s\n' "PASS ${file##*/}: $archs, deployment target <= $declared, only system or embedded libraries"
done
test -f "$app/Contents/Resources/Licenses/OpenSSL.txt"
test -f "$app/Contents/Resources/Licenses/PostgreSQL.txt"
test -s "$app/Contents/Resources/Licenses/MySQL.txt"
