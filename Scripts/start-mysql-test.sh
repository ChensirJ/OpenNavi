#!/bin/sh
set -eu
: "${WORKBENCH_TEST_MYSQLPASSWORD:?Set a disposable test password first}"
export MYSQL_ROOT_PASSWORD="$WORKBENCH_TEST_MYSQLPASSWORD"
name=opennavi-mysql-test
docker rm -f "$name" >/dev/null 2>&1 || true
docker run -d --name "$name" \
  -e MYSQL_ROOT_PASSWORD \
  -e MYSQL_DATABASE=opennavi \
  -p 127.0.0.1:13306:3306 mysql:8.4 >/dev/null
printf '%s\n' "Started $name: 127.0.0.1:13306 / root / opennavi"
