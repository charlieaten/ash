#!/bin/sh
# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

set -eu

if [ "$#" -ne 1 ] && [ "$#" -ne 3 ]; then
  echo "Usage: sh $0 /path/to/tastebuds [/path/to/ash_sql /path/to/ash_postgres]" >&2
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

if [ "$#" -eq 3 ]; then
  SPARK_PARITY_ASH=$(cd "$ash_dir" && pwd)
  SPARK_PARITY_ASH_SQL=$(cd "$2" && pwd)
  SPARK_PARITY_ASH_POSTGRES=$(cd "$3" && pwd)
  SPARK_PARITY_LOCAL_ADAPTERS=1
  export SPARK_PARITY_ASH SPARK_PARITY_ASH_SQL SPARK_PARITY_ASH_POSTGRES SPARK_PARITY_LOCAL_ADAPTERS

  mix_dir="$database_dir/mix"
  mkdir -p "$mix_dir/config" "$mix_dir/deps"
  cp "$tastebuds_dir/mix.lock" "$mix_dir/mix.lock"
  cat > "$mix_dir/mix.exs" <<'EOF'
defmodule Spark.PostgresParity.MixProject do
  use Mix.Project

  def project do
    [
      app: :spark_postgres_parity,
      version: "0.0.0",
      consolidate_protocols: false,
      deps: [
        {:ash, path: System.fetch_env!("SPARK_PARITY_ASH"), override: true},
        {:ash_sql, path: System.fetch_env!("SPARK_PARITY_ASH_SQL"), override: true},
        {:ash_postgres, path: System.fetch_env!("SPARK_PARITY_ASH_POSTGRES")},
        {:picosat_elixir, "~> 0.2"}
      ]
    ]
  end
end
EOF

  cat > "$mix_dir/config/config.exs" <<'EOF'
import Config

config :ash, :default_string_length_count, :codepoints
config :ash, :no_join_mnesia_ets, :dynamic
config :ash, :policies, no_filter_static_forbidden_reads?: false
config :ash, :validate_domain_config_inclusion?, false
config :ash, :validate_domain_resource_inclusion?, false
config :logger, level: :warning
config :spark, :skip_diagnostic_warnings, true
EOF

  tastebuds_deps=${TASTEBUDS_DEPS_PATH:-"$tastebuds_dir/deps"}
  if [ -d "$tastebuds_deps" ]; then
    for manifest in "$tastebuds_deps"/*/.hex; do
      if [ -f "$manifest" ]; then
        cp -R "$(dirname "$manifest")" "$mix_dir/deps/"
      fi
    done
  else
    (cd "$mix_dir" && MIX_ENV=test mix deps.get)
  fi

  (cd "$mix_dir" && MIX_ENV=test mix compile)
else
  mix_dir="$ash_dir"
fi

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

cd "$mix_dir"
MIX_ENV=test mix run --no-start "$ash_dir/test/spark_file/integration/tastebuds_comment_like.exs" \
  "$tastebuds_dir" "$socket_dir"
