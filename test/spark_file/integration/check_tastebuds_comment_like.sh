#!/bin/sh
# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

set -eu

if [ "$#" -ne 1 ]; then
  echo "Usage: sh $0 /path/to/tastebuds" >&2
  exit 1
fi

tastebuds_dir=$(cd "$1" && pwd)
ash_dir=$(cd "$(dirname "$0")/../../.." && pwd)
postgres_bin=$(pg_config --bindir)
database_dir=$(mktemp -d /tmp/ash-spark-pg.XXXXXX)
socket_dir="$database_dir/socket"
cleanup() {
  if [ -f "$database_dir/data/postmaster.pid" ] &&
      ! "$postgres_bin/pg_ctl" -D "$database_dir/data" -m fast -w stop >/dev/null 2>&1; then
    echo "PostgreSQL did not stop. Its temporary files are in $database_dir" >&2
    return 1
  fi
  rm -rf "$database_dir"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir "$socket_dir"
if ! "$postgres_bin/initdb" -D "$database_dir/data" --no-locale --encoding=UTF8 \
    --username=spark_parity --auth-local=trust --auth-host=reject >"$database_dir/initdb.log" 2>&1; then
  cat "$database_dir/initdb.log" >&2
  exit 1
fi

if ! "$postgres_bin/pg_ctl" -D "$database_dir/data" -l "$database_dir/postgres.log" \
    -o "-k $socket_dir -c listen_addresses=''" -w start; then
  cat "$database_dir/postgres.log" >&2
  exit 1
fi

cd "$ash_dir"
MIX_ENV=test mix run --no-start test/spark_file/integration/tastebuds_comment_like.exs "$tastebuds_dir" "$socket_dir"
