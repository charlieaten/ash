# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Error.Query.MissingAggregateReadArguments do
  @moduledoc "Used when an aggregate path cannot supply required arguments to a read action."

  use Splode.Error,
    fields: [:resource, :action, :arguments, relationship_path: [], terminal?: false],
    class: :invalid

  def message(error) do
    message =
      "Read action #{inspect(error.action)} on #{inspect(error.resource)} requires arguments #{inspect(error.arguments)}."

    if error.terminal? do
      message
    else
      message <> " Supply them in the relationship's read_action_arguments."
    end
  end
end
