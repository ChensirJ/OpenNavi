#!/bin/sh
# Non-installing release check. No changes to /Applications or the login keychain.
set -eu
cd "$(dirname "$0")/.."
. Scripts/version.sh
name="OpenNavi-$OPENNAVI_VERSION-macOS-$(uname -m).pkg"
(cd dist && shasum -a 256 -c "$name.sha256")
temp=$(mktemp -d)
trap 'find "$temp" -depth -delete' EXIT
pkgutil --expand-full "dist/$name" "$temp/extracted"
app=$(find "$temp/extracted" -type d -path '*/Applications/OpenNavi.app' -print -quit)
test -n "$app"
info="$app/Contents/Info.plist"
test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$info")" = "$OPENNAVI_VERSION"
test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$info")" = "$OPENNAVI_BUILD"
test "$(/usr/libexec/PlistBuddy -c 'Print LSMinimumSystemVersion' "$info")" = "$OPENNAVI_MIN_MACOS"
sh Scripts/verify-bundled-runtime.sh "$app"
mkdir "$temp/store"
/usr/bin/sqlite3 "$temp/test.sqlite" 'CREATE TABLE audit(value TEXT)'
python3 - "$temp" <<'PY'
import json, pathlib, sys, time, uuid
root=pathlib.Path(sys.argv[1])
def key(): return str(uuid.uuid4())
job=key()
start=int(time.time())-978307200-10
step=dict(id=key(),kind="执行 SQL",sql="INSERT INTO audit VALUES ('ran')",file="",schema="",table="",replaceFile=False)
task=dict(id=job,name="Smoke",destination=dict(engine="sqlite",address=[str(root/"test.sqlite")]),stopOnError=True,steps=[step])
rule=dict(id=key(),jobID=job,enabled=True,firstFire=start,repeatMinutes=0,nextFire=start)
(root/"store"/"jobs.json").write_text(json.dumps(dict(jobs=[task],schedules=[rule],runs=[])))
PY
for pass in 1 2; do
    /usr/bin/sandbox-exec -p '(version 1) (allow default) (deny file-read* (subpath "/opt/homebrew") (subpath "/usr/local") (subpath "/opt/local"))' \
        "$app/Contents/MacOS/OpenNavi" --batch-scheduler "$temp/store"
    test "$(/usr/bin/sqlite3 "$temp/test.sqlite" "SELECT count(*) FROM audit WHERE value='ran'")" = 1
done
echo "PASS $OPENNAVI_VERSION ($OPENNAVI_BUILD): extracted package, no Homebrew, SQLite job executed exactly once"
