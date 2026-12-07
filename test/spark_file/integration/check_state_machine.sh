#!/bin/sh
# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

set -eu

if [ "$#" -ne 2 ]; then
  echo "Usage: sh $0 /path/to/ash_state_machine/ebin /path/to/ash-spark.vsix" >&2
  exit 1
fi

extension_ebin=$(cd "$1" && pwd)
if [ ! -f "$extension_ebin/Elixir.AshStateMachine.beam" ]; then
  echo "AshStateMachine BEAM files are required in $extension_ebin" >&2
  exit 1
fi

ash_dir=$(cd "$(dirname "$0")/../../.." && pwd)
unpacked=$(mktemp -d "${TMPDIR:-/tmp}/ash-spark-state-check.XXXXXX")
trap 'rm -rf -- "$unpacked"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
unzip -q "$2" -d "$unpacked"

cd "$ash_dir"
export MIX_ENV=test
export SPARK_CHECK_EXTENSION_EBIN="$extension_ebin"
mix run test/spark_file/integration/state_machine.exs

# Mix prunes code paths outside the project during compilation. Append the
# compiled extension after that step, before running each LSP backend task.
mix_wrapper="$unpacked/mix-with-state-machine"
cat > "$mix_wrapper" <<'SCRIPT'
#!/bin/sh
exec mix run --no-start --no-compile -e '
Code.append_path(System.fetch_env!("SPARK_CHECK_EXTENSION_EBIN"))
Code.require_file("test/spark_file/integration/registered_extension.exs")
[task | args] = System.argv()
Mix.Task.run(task, args)
' -- "$@"
SCRIPT
chmod +x "$mix_wrapper"
node test/spark_file/integration/check_state_machine_lsp.cjs "$unpacked/extension" "$mix_wrapper"
