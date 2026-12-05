# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.UnicodeTest do
  use ExUnit.Case, async: true

  alias Ash.SparkFile.Completion
  alias SparkExamples.Unicode.{Author, Entry}

  @source """
  spark 1
  resource SparkExamples.Unicode.Author do
      domain SparkExamples.Unicode
      storage ets
      attributes do
          uuid_primary_key :id
          attribute :名, :string
          attribute :actif?, :boolean, default: true
      end
      actions do
          defaults [:read, create: [:名]]
      end
  end

  resource SparkExamples.Unicode.Entry do
      domain SparkExamples.Unicode
      storage ets
      attributes do
          uuid_primary_key :id
          attribute :café, :string
          attribute :利用者, :integer
      end
      relationships do
          belongs_to :auteur_été, SparkExamples.Unicode.Author
      end
      actions do
          defaults [:read]
          create :publier_été do
              accept [:cafe\u0301, :利用者, :auteur_été_id]
          end
          read :chercher do
              argument :seuil_été, :integer
              filter expr(利用者 >= arg(:seuil_été) and auteur_été.
                  actif?)
          end
      end
      calculations do
          calculate :résumé, :string, expr(cafe\u0301 <> " " <> auteur_été.名)
      end
  end
  """

  test "Unicode action names, symbols, arguments and paths compile and run through Ash" do
    modules =
      [{"unicode.spark", @source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_unicode.ex")

    on_exit(fn ->
      for {module, _} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    author = Ash.create!(Author, %{名: "Akira"})

    [result] =
      Entry
      |> Ash.create!(%{café: "Bonjour", 利用者: 3, auteur_été_id: author.id}, action: :publier_été)
      |> then(fn entry ->
        assert Map.fetch!(entry, :café) == "Bonjour"
        Ash.Query.for_read(Entry, :chercher, %{seuil_été: 2}) |> Ash.read!(load: [:résumé])
      end)

    assert result.résumé == "Bonjour Akira"
    assert [] == Entry |> Ash.Query.for_read(:chercher, %{seuil_été: 4}) |> Ash.read!()
  end

  test "offers Unicode field and relationship names in expression and action contexts" do
    labels = fn suffix ->
      Completion.items(
        "spark 1\nresource SparkExamples.Unicode.Entry do\n" <> suffix,
        [],
        %{},
        fn ->
          [@source]
        end
      )
      |> Enum.map(& &1.label)
    end

    assert "café" in labels.("  actions do\n    read :list do\n      filter expr(")
    assert "名" in labels.("  actions do\n    read :list do\n      filter expr(auteur_été.")
    assert ":利用者" in labels.("  actions do\n    create :publish do\n      accept [")
  end
end
