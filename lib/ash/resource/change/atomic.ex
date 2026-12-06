# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Resource.Change.Atomic do
  @moduledoc false
  use Ash.Resource.Change

  @doc false
  def opt_schema do
    [
      cast_atomic?: [
        type: :boolean,
        default: true,
        doc: "Apply the attribute's atomic type cast."
      ]
    ]
  end

  @impl true
  def temporal_safe?(_opts), do: true

  @impl true
  def change(changeset, opts, _) do
    if opts[:cast_atomic?] do
      Ash.Changeset.atomic_update(changeset, opts[:attribute], opts[:expr])
    else
      Ash.Changeset.atomic_update(changeset, opts[:attribute], {:atomic, opts[:expr]})
    end
  end

  @impl true
  def atomic(_changeset, opts, _context) do
    if opts[:cast_atomic?] do
      {:atomic, %{opts[:attribute] => opts[:expr]}}
    else
      {:atomic, %{opts[:attribute] => {:atomic, opts[:expr]}}}
    end
  end
end
