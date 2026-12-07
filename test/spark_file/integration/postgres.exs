# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

app_lib = System.fetch_env!("SPARK_CHECK_APP_LIB")

for dependency <- ~w(ash_postgres ash_sql ecto ecto_sql postgrex db_connection) do
  true = Code.prepend_path(Path.join([app_lib, dependency, "ebin"]))
end

providers =
  :ash
  |> Application.get_env(:spark_file_extensions, [])
  |> Keyword.update(:resource, [AshPostgres.DataLayer], &[AshPostgres.DataLayer | &1])

Application.put_env(:ash, :spark_file_extensions, providers)

defmodule SparkExamples.Integration.PostgresRepo do
  use AshPostgres.Repo, otp_app: :ash, warn_on_missing_ash_functions?: false

  def min_pg_version, do: %Version{major: 16, minor: 0, patch: 0}
end
