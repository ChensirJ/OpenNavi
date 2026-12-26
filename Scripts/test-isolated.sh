#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
pw=$(uuidgen)
mysql= pg= redis=
cleanup() {
    for id in "$mysql" "$pg" "$redis"; do
        if [ -n "$id" ]; then docker stop -t 2 "$id" >/dev/null || true; fi
    done
}
trap cleanup EXIT
mysql=$(docker run --pull never --rm -d -p 127.0.0.1::3306 -e MYSQL_ROOT_PASSWORD="$pw" -e MYSQL_DATABASE=opennavi mysql:8.4)
pg=$(docker run --pull never --rm -d -p 127.0.0.1::5432 -e POSTGRES_PASSWORD="$pw" postgres:16)
redis=$(docker run --pull never --rm -d -p 127.0.0.1::6379 redis:7-alpine)
port() { docker port "$1" "$2/tcp" | cut -d: -f2; }
export OPENNAVI_TEST_MYSQL_PASSWORD="$pw" WORKBENCH_TEST_PGPASSWORD="$pw"
OPENNAVI_TEST_MYSQL_PORT=$(port "$mysql" 3306)
WORKBENCH_TEST_PGPORT=$(port "$pg" 5432)
OPENNAVI_TEST_REDIS_PORT=$(port "$redis" 6379)
: "${OPENNAVI_TEST_MYSQL_PORT:?}" "${WORKBENCH_TEST_PGPORT:?}" "${OPENNAVI_TEST_REDIS_PORT:?}"
export OPENNAVI_TEST_MYSQL_PORT WORKBENCH_TEST_PGPORT OPENNAVI_TEST_REDIS_PORT
n=0
until docker exec "$mysql" mysqladmin -h127.0.0.1 ping >/dev/null 2>&1 && docker exec "$pg" pg_isready -h 127.0.0.1 >/dev/null; do
    n=$((n+1))
    [ "$n" -lt 90 ] || exit 1
    sleep 1
done
sh Scripts/verify-navicat-features.sh
if [ "${OPENNAVI_FULL_TEST:-0}" = 1 ]; then
    export WORKBENCH_TEST_MYSQLPORT="$OPENNAVI_TEST_MYSQL_PORT" WORKBENCH_TEST_MYSQLPASSWORD="$pw"
    export WORKBENCH_LARGE_PG_ROWS=${WORKBENCH_LARGE_PG_ROWS:-1000000}
    sh Scripts/verify-databases.sh
fi
