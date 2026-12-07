# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.HoverTest do
  use ExUnit.Case, async: true

  alias Ash.SparkFile.Hover

  @source """
  spark 1
  resource HoverExample.Post do
    @title_doc "Title shown in the feed."
    storage embedded
    resource do
      description "A post that appears in the feed."
    end
    attributes do
      attribute :title, :string, description: @title_doc
      attribute :labels, {:array, :string}
    end
    pipelines do
      pipeline :prepare, description: "The earlier declaration."
      pipeline :prepare do
        description "Normalize user input."
      end
    end
    actions do
      update :publish do
        description "Publish the draft."
        pipe_through [:prepare]
      end
    end
  end
  """

  test "shows descriptions for module and entity names" do
    assert %{
             detail: "resource HoverExample.Post",
             documentation: "A post that appears in the feed."
           } =
             hover("resource HoverExample.Post", "HoverExample.Post")

    assert %{detail: "attribute :title, :string", documentation: "Title shown in the feed."} =
             hover("attribute :title", ":title")

    assert %{detail: "attribute :labels, {:array, :string}"} =
             hover("attribute :labels", ":labels")

    assert %{detail: "update :publish", documentation: "Publish the draft."} =
             hover("update :publish", ":publish")
  end

  test "pipeline references use the description of the declaration Ash selects" do
    assert %{detail: "pipeline :prepare", documentation: "Normalize user input."} =
             hover("pipe_through [:prepare", ":prepare")

    assert %{documentation: "The earlier declaration."} =
             hover("pipeline :prepare,", ":prepare")
  end

  defp hover(context, label) do
    {start, _} = :binary.match(@source, context)
    {offset, length} = :binary.match(context, label)
    Hover.item({@source, start + offset + length}, label)
  end
end
