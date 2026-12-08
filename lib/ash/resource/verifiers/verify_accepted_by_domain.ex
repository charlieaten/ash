# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Resource.Verifiers.VerifyAcceptedByDomain do
  @moduledoc false
  use Spark.Dsl.Verifier

  alias Spark.Error.DslError

  def verify(dsl) do
    domain = Spark.Dsl.Verifier.get_persisted(dsl, :domain)
    resource = Spark.Dsl.Verifier.get_persisted(dsl, :module)

    cond do
      is_nil(domain) or not Code.ensure_loaded?(domain) ->
        :ok

      not Spark.Dsl.is?(domain, Ash.Domain) ->
        domain_error(resource, "#{inspect(domain)} is not an Ash domain.")

      match?({:ok, _}, Ash.Domain.Info.resource(domain, resource)) ->
        :ok

      true ->
        domain_error(resource, """
        Resource #{inspect(resource)} declared that its domain is #{inspect(domain)}, but that
        domain does not accept this resource.

        The most likely cause for this is missing a call to `resource #{inspect(resource)}`
        in the `resources` block of #{inspect(domain)}.
        """)
    end
  end

  defp domain_error(resource, message) do
    {:error, DslError.exception(module: resource, path: [:domain], message: message)}
  end
end
