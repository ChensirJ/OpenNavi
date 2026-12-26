#!/bin/sh
# Default mode requires a disposable stock macOS GUI session. --payload is a
# separate smoke test on a development host and does not claim a clean install.
set -eu
mode=clean
if [ "${1:-}" = --payload ]; then mode=payload; shift; fi
[ "$#" -eq 5 ] || { printf '%s\n' "Usage: $0 [--payload] PACKAGE PG_HOST PG_PORT PG_DATABASE PG_USER" >&2; exit 64; }
: "${WORKBENCH_TEST_PGPASSWORD:?Set the isolated PostgreSQL password}"
: "${WORKBENCH_TEST_CA:?Set the test CA certificate path}"
pkg=$1
host=$2
port=$3
database=$4
user=$5
app=/Applications/OpenNavi.app
temp_created=$(mktemp -d)
temp=$(cd "$temp_created" && pwd -P)
store="$temp/store"
label="local.opennavi.cleanverify.$(uuidgen)"
domain="gui/$(id -u)"
keychain="$HOME/Library/Keychains/login.keychain-db"
if [ "$mode" = payload ]; then
    keychain="$temp/payload.keychain"
    keychain_password=$(uuidgen)
fi
config="$temp/$label.plist"
cleanup() {
    if [ -n "${gui_pid:-}" ]; then kill -TERM "$gui_pid" 2>/dev/null || true; fi
    launchctl bootout "$domain/$label" >/dev/null 2>&1 || true
    if [ "$mode" = payload ]; then
        security delete-keychain "$keychain" >/dev/null 2>&1 || true
    elif [ -n "${account:-}" ]; then
        security delete-generic-password -a "$account" -s local.databaseworkbench.scheduled-postgresql "$keychain" >/dev/null 2>&1 || true
    fi
    find "$temp" -depth -delete
}
trap cleanup EXIT

sw_vers
if [ "$mode" = clean ]; then
    test ! -e "$app"
    test ! -e /Applications/DatabaseWorkbench.app
    for path in /opt/homebrew /usr/local/bin/brew /usr/local/lib/libpq.dylib /usr/local/lib/libpq.5.dylib /opt/local/lib/libpq.5.dylib; do
        test ! -e "$path" || { printf '%s\n' "Not a clean guest: $path exists" >&2; exit 1; }
    done
    if command -v brew >/dev/null 2>&1 || command -v psql >/dev/null 2>&1; then
        printf '%s\n' 'Not a clean guest: found Homebrew or a PostgreSQL client in PATH' >&2; exit 1
    fi
    printf '%s\n' 'PASS no Homebrew or external PostgreSQL installation; application not previously installed'
    sudo -n installer -pkg "$pkg" -target /
pkgutil --pkg-info local.opennavi.pkg
else
    pkgutil --expand-full "$pkg" "$temp/expanded"
    app=$(find "$temp/expanded" -type d -name OpenNavi.app -print -quit)
    test -n "$app"
    test -x /usr/bin/sandbox-exec
    printf '%s\n' 'Testing extracted payload on the development host, with package-manager paths denied to the background worker (not a clean install)'
fi
binary="$app/Contents/MacOS/OpenNavi"
codesign --verify --deep --strict "$app"
test -f "$app/Contents/Frameworks/libpq.5.dylib"
test -f "$app/Contents/Frameworks/libmysqlclient.24.dylib"
test -f "$app/Contents/Frameworks/libssl.3.dylib"
test -f "$app/Contents/Frameworks/libcrypto.3.dylib"
open -n "$app"
attempt=0
until pgrep -f "^$binary$" > "$temp/gui-pid"; do
    attempt=$((attempt + 1)); test "$attempt" -lt 20; sleep 1
done
gui_pid=$(head -n 1 "$temp/gui-pid")
printf '%s\n' "PASS packaged app launched a GUI process: $gui_pid"
kill -TERM "$gui_pid"
attempt=0
while pgrep -f "^$binary$" >/dev/null; do
    attempt=$((attempt + 1)); test "$attempt" -lt 15; sleep 1
done
gui_pid=
printf '%s\n' 'PASS GUI closed before background fixture was installed'

mkdir -p "$store"
cp "$WORKBENCH_TEST_CA" "$store/root.crt"
cat > "$store/loader-trace.sh" <<'SH'
#!/bin/sh
export DYLD_PRINT_LIBRARIES=1
exec "$@"
SH
if [ "$mode" = payload ]; then
    security create-keychain -p "$keychain_password" "$keychain"
    security unlock-keychain -p "$keychain_password" "$keychain"
fi
sqlite="$store/test.sqlite"
/usr/bin/sqlite3 "$sqlite" 'CREATE TABLE audit (message TEXT NOT NULL)'
cat > "$temp/seed.js" <<'JXA'
ObjC.import('Foundation');
function run(argv) {
    const [directory, sqlite, host, port, database, user, pgJob, sqliteJob, pgStep, sqliteStep, pgRule, sqliteRule, label, bin, keychain, mode] = argv;
    const start = Math.floor(Date.now() / 1000) - 978307200 + 8;
    const pg = [host, port, database, user, 'verify-full'];
    const exportSQL = "SELECT CASE WHEN ssl THEN 'verified-tls' ELSE 'not-tls' END AS result, version AS protocol FROM pg_catalog.pg_stat_ssl WHERE pid = pg_catalog.pg_backend_pid()";
    const items = [
        { id: pgJob, name: 'Bundled PostgreSQL TLS', destination: { engine: 'postgres', address: pg }, stopOnError: true,
          steps: [{ id: pgStep, kind: '导出 CSV', sql: exportSQL, file: directory + '/connection.csv', schema: '', table: '', replaceFile: false }] },
        { id: sqliteJob, name: 'Bundled SQLite', destination: { engine: 'sqlite', address: [sqlite] }, stopOnError: true,
          steps: [{ id: sqliteStep, kind: '执行 SQL', sql: "INSERT INTO audit VALUES ('ran headlessly')", file: '', schema: '', table: '', replaceFile: false }] }
    ];
    const schedules = [pgRule, sqliteRule].map((id, i) => ({ id, jobID: items[i].id, enabled: true, firstFire: start, repeatMinutes: 0, nextFire: start }));
    function write(text, path) {
        if (!$(text).writeToFileAtomicallyEncodingError(path, true, $.NSUTF8StringEncoding, null)) throw Error('Cannot write ' + path);
    }
    function xml(s) { return s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;'); }
    write(JSON.stringify({ jobs: items, runs: [], schedules }), directory + '/jobs.json');
    const command = [bin, '--batch-scheduler', directory, keychain];
    if (mode === 'payload') command.unshift('/usr/bin/sandbox-exec', '-p',
        '(version 1) (allow default) (deny file-read* (subpath "/opt/homebrew") (subpath "/usr/local") (subpath "/opt/local"))',
        '/bin/sh', directory + '/loader-trace.sh');
    write('<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>' +
        '<key>Label</key><string>' + xml(label) + '</string><key>ProgramArguments</key><array>' +
        command.map(x => '<string>' + xml(x) + '</string>').join('') +
        '</array><key>RunAtLoad</key><true/><key>StartInterval</key><integer>15</integer>' +
        '<key>StandardErrorPath</key><string>' + xml(directory + '/loader.log') + '</string>' +
        '<key>EnvironmentVariables</key><dict><key>DYLD_PRINT_LIBRARIES</key><string>1</string><key>PGSSLROOTCERT</key><string>' +
        xml(directory + '/root.crt') + '</string></dict></dict></plist>', directory + '/agent.plist');
    return pgJob + ':' + pg.map(x => $(x).lengthOfBytesUsingEncoding($.NSUTF8StringEncoding) + ':' + x).join('');
}
JXA
account=$(osascript -l JavaScript "$temp/seed.js" "$store" "$sqlite" "$host" "$port" "$database" "$user" \
    "$(uuidgen)" "$(uuidgen)" "$(uuidgen)" "$(uuidgen)" "$(uuidgen)" "$(uuidgen)" "$label" "$binary" "$keychain" "$mode")
mv "$store/agent.plist" "$config"
security add-generic-password -a "$account" -s local.databaseworkbench.scheduled-postgresql \
    -w "$WORKBENCH_TEST_PGPASSWORD" -T "$binary" "$keychain"
if [ "$mode" = clean ]; then
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k admin "$keychain" >/dev/null 2>&1 || true
fi
launchctl bootstrap "$domain" "$config"

cat > "$temp/check.js" <<'JXA'
ObjC.import('Foundation');
function run(argv) {
    const value = $.NSString.stringWithContentsOfFileEncodingError(argv[0], $.NSUTF8StringEncoding, null);
    const snapshot = JSON.parse(ObjC.unwrap(value));
    return snapshot.runs.filter(r => r.status !== 'running').map(r => r.jobName + ': ' + r.status + ' ' + r.message).join('\n');
}
JXA
attempt=0
while :; do
    history=$(osascript -l JavaScript "$temp/check.js" "$store/jobs.json")
    rows=$(/usr/bin/sqlite3 "$sqlite" 'SELECT count(*) FROM audit')
    if [ "$rows" -eq 1 ] && [ -f "$store/connection.csv" ]; then break; fi
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 45 ]; then
        printf '%s\n' "$history"
        launchctl print "$domain/$label"
        if [ -f "$store/loader.log" ]; then tail -40 "$store/loader.log"; fi
        exit 1
    fi
    sleep 1
done
grep -E '"verified-tls","TLSv1\.[23]"' "$store/connection.csv"
printf '%s\n' "$history"
for library in libpq.5.dylib libssl.3.dylib libcrypto.3.dylib libmysqlclient.24.dylib; do
    grep -m 1 -F "$app/Contents/Frameworks/$library" "$store/loader.log"
done
printf '%s\n' "PASS $mode: GUI startup, bundled PostgreSQL verify-full TLS, and scheduled SQLite/PostgreSQL jobs with GUI closed"
