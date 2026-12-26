#!/bin/sh
# Run against the final installer after signing, notarizing and stapling it.
set -eu

if [ "$#" -ne 1 ] || [ ! -f "$1" ]; then
    printf 'Usage: %s /path/to/OpenNavi.pkg\n' "$0" >&2
    exit 64
fi
case "$1" in
    /*) package=$1 ;;
    *) package="$PWD/$1" ;;
esac

failed=0
if signature=$(LC_ALL=C pkgutil --check-signature "$package" 2>&1) &&
   printf '%s\n' "$signature" | grep -Eq '^[[:space:]]*1\.[[:space:]]+Developer ID Installer:'; then
    printf '%s\n' 'PASS installer signature: trusted Developer ID Installer'
else
    printf '%s\n' 'FAIL installer signature: expected a trusted Developer ID Installer certificate'
    failed=1
fi
printf '%s\n' "$signature"

if stapler=$(xcrun stapler validate "$package" 2>&1); then
    printf '%s\n' 'PASS notarization: stapled ticket validated'
else
    printf '%s\n' 'FAIL notarization: unable to validate a stapled ticket'
    failed=1
fi
printf '%s\n' "$stapler"

if assessment=$(LC_ALL=C spctl --assess --type install --verbose=4 "$package" 2>&1); then
    printf '%s\n' 'PASS Gatekeeper: installer accepted'
else
    printf '%s\n' 'FAIL Gatekeeper: installer assessment did not pass'
    failed=1
fi
printf '%s\n' "$assessment"
exit "$failed"
