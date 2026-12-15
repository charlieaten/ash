# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Test.Resource.Changes.DestroyRelatedTest do
  use ExUnit.Case, async: true

  import Ash.Test.Helpers
  import Spark.Test

  defmodule Item do
    use Ash.Resource, domain: Ash.Test.Domain, data_layer: Ash.DataLayer.Ets

    ets do
      private? true
    end

    identities do
      identity :owner_viewer, [:owner_id, :viewer_id], pre_check_with: Ash.Test.Domain
      identity :partial, [:owner_id], where: expr(viewer_id == 9), pre_check_with: Ash.Test.Domain
    end

    actions do
      defaults [:read, :destroy, create: [:id, :owner_id, :viewer_id]]

      destroy :with_reason do
        argument :reason, :string, allow_nil?: false
      end

      destroy :discard do
        argument :reason, :string, allow_nil?: false, default: "old"
      end

      read :visible do
        filter expr(viewer_id == 7)
      end
    end

    attributes do
      attribute :id, :integer, primary_key?: true, allow_nil?: false
      attribute :owner_id, :integer
      attribute :viewer_id, :integer
    end
  end

  defmodule Owner do
    use Ash.Resource, domain: Ash.Test.Domain, data_layer: Ash.DataLayer.Ets

    ets do
      private? true
    end

    attributes do
      attribute :id, :integer, primary_key?: true, allow_nil?: false
      attribute :shared_id, :integer, default: 1
      attribute :optional_id, :integer
    end

    relationships do
      has_many :shared_items, Item do
        source_attribute :shared_id
        destination_attribute :owner_id
        filter expr(id == parent(id))
      end

      has_many :items, Item

      has_one :optional_item, Item do
        source_attribute :optional_id
        destination_attribute :id
      end

      has_many :scoped, Item do
        filter expr(id != 2)
      end

      has_many :matching, Item do
        filter expr(id == parent(id))
      end

      has_one :first_item, Item do
        destination_attribute :id
      end
    end

    actions do
      defaults [:read, create: [:id]]

      update :prune do
        require_atomic? false
        argument :item_id, :integer

        change destroy_related(:scoped,
                 by: [id: arg(:item_id)],
                 action: :discard,
                 on_no_match: :ignore
               )
      end

      update :forget do
        change destroy_related(:items, by: [viewer_id: actor(:id)])
      end

      update :clear_shared do
        change destroy_related(:shared_items, by: [viewer_id: 7])
      end

      update :matching do
        require_atomic? false
        change destroy_related(:matching, by: [viewer_id: 7], on_no_match: :ignore)
      end

      update :strict do
        require_atomic? false
        change destroy_related(:items, by: [id: 42])
      end

      update :missing_source do
        require_atomic? false
        change destroy_related(:optional_item, on_no_match: :ignore)
      end

      update :extra do
        require_atomic? false
        change destroy_related(:items, by: [id: 1, viewer_id: 8], on_no_match: :ignore)
      end

      update :clear do
        require_atomic? false
        change destroy_related(:first_item)
      end

      destroy :remove do
        require_atomic? false

        change destroy_related(:items,
                 read_action: :visible,
                 on_no_match: :ignore,
                 after_action?: false,
                 by: [id: context(:selected)]
               )
      end

      create :replace do
        accept [:id]
        argument :viewer, :integer, allow_nil?: false
        change destroy_related(:items, by: [viewer_id: arg(:viewer)])
      end
    end
  end

  setup do
    for {id, owner, viewer} <- [{1, 1, 7}, {2, 1, 8}, {3, 2, 7}, {4, 2, 8}] do
      Ash.create!(Item, %{id: id, owner_id: owner, viewer_id: viewer})
    end

    :ok
  end

  defp remaining, do: Item |> Ash.read!() |> Enum.map(& &1.id) |> Enum.sort()

  test "intersects source keys, relationship filters and source arguments" do
    owner = Ash.create!(Owner, %{id: 1})
    Ash.update!(owner, %{item_id: 2}, action: :prune)
    Ash.update!(owner, %{item_id: 3}, action: :prune)
    Ash.update!(owner, %{}, action: :extra)
    assert remaining() == [1, 2, 3, 4]
    Ash.update!(owner, %{item_id: 1}, action: :prune)
    assert remaining() == [2, 3, 4]
  end

  test "rejects missing identifiers even when no match would be ignored" do
    owner = Ash.create!(Owner, %{id: 1})

    for params <- [%{}, %{item_id: nil}] do
      assert {:error, error} = Ash.update(owner, params, action: :prune)
      assert Exception.message(error) =~ "must be present for destroy_related"
    end

    assert {:error, error} = Ash.update(owner, %{}, action: :missing_source)
    assert Exception.message(error) =~ "must be present for destroy_related"
    assert {:error, _} = Ash.destroy(owner, action: :remove)
    assert remaining() == [1, 2, 3, 4]
  end

  test "rejects missing or invalid actor IDs without authorization" do
    owner = Ash.create!(Owner, %{id: 1})

    for actor <- [nil, %{id: nil}, %{id: "bad"}, %{id: [in: [7, 8]]}] do
      assert {:error, _} =
               Ash.update(owner, %{}, actor: actor, action: :forget, authorize?: false)
    end

    assert remaining() == [1, 2, 3, 4]
  end

  test "uses the actor when updating atomically" do
    owner = Ash.create!(Owner, %{id: 1})
    Ash.update!(owner, %{}, actor: %{id: 7}, action: :forget)
    assert remaining() == [2, 3, 4]
  end

  test "requires a match by default" do
    owner = Ash.create!(Owner, %{id: 1})

    assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{}]}} =
             Ash.update(owner, %{}, action: :strict)

    assert remaining() == [1, 2, 3, 4]
  end

  test "requires a match for each source in an atomic batch by default" do
    for id <- [1, 3], do: Ash.create!(Owner, %{id: id})

    result =
      Ash.bulk_update(Owner, :forget, %{},
        actor: %{id: 7},
        strategy: :atomic,
        return_errors?: true
      )

    assert result.error_count > 0

    assert [%Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{resource: Item}]}] =
             result.errors
  end

  test "rejects ambiguous parent filters before deleting any shared items" do
    for id <- [1, 3], do: Ash.create!(Owner, %{id: id})

    result = Ash.bulk_update(Owner, :clear_shared, %{}, strategy: :atomic, return_errors?: true)
    assert result.error_count > 0
    assert Exception.message(hd(result.errors)) =~ "cannot verify parent filters"
    assert remaining() == [1, 2, 3, 4]
  end

  test "supports direct has_one relationships" do
    owner = Ash.create!(Owner, %{id: 1})
    Ash.update!(owner, %{}, action: :clear)
    assert remaining() == [2, 3, 4]
  end

  test "respects a custom read action, context and before-action timing" do
    owner = Ash.create!(Owner, %{id: 1})
    Ash.destroy!(owner, action: :remove, context: %{selected: 2})
    assert remaining() == [1, 2, 3, 4]
    other = Ash.create!(Owner, %{id: 2})
    Ash.destroy!(other, action: :remove, context: %{selected: 3})
    assert remaining() == [1, 2, 4]
  end

  test "keeps each bulk create input paired with its parent" do
    Ash.bulk_create!([%{id: 1, viewer: 7}, %{id: 2, viewer: 8}], Owner, :replace,
      return_errors?: true
    )

    assert remaining() == [2, 3]
  end

  test "applies the relationship filter for each parent in a bulk update" do
    owners = for id <- [1, 2], do: Ash.create!(Owner, %{id: id})
    Ash.bulk_update!(owners, :matching, %{}, strategy: :stream, return_errors?: true)
    assert remaining() == [2, 3, 4]
  end

  test "scopes atomic bulk operations to the source query and actor" do
    for id <- [1, 2], do: Ash.create!(Owner, %{id: id})
    require Ash.Query
    query = Ash.Query.filter(Owner, id == 2)

    Ash.bulk_update!(query, :forget, %{},
      actor: %{id: 8},
      strategy: :atomic,
      return_errors?: true
    )

    assert remaining() == [1, 2, 3]
  end

  test "rejects incomplete keys, including conditional identities and has_one" do
    error =
      assert_dsl_error do
        defposts do
          relationships do
            has_one :item, Item, destination_attribute: :owner_id
          end

          actions do
            update :clear do
              change destroy_related(:item)
            end
          end
        end
      end

    assert error.message =~ "primary key or unconditional identity"
  end

  test "rejects nonexistent action arguments" do
    error =
      assert_dsl_error do
        defposts do
          relationships do
            has_many :items, Item, destination_attribute: :owner_id
          end

          actions do
            update :clear do
              change destroy_related(:items, by: [id: arg(:typo)])
            end
          end
        end
      end

    assert error.message =~ "Unknown argument"
  end

  test "rejects unknown destination attributes even alongside a primary key" do
    error =
      assert_dsl_error do
        defposts do
          relationships do
            has_many :items, Item, destination_attribute: :owner_id
          end

          actions do
            update :clear do
              change destroy_related(:items, by: [id: 1, typo: 2])
            end
          end
        end
      end

    assert error.message =~ "Unknown destination attribute :typo"
  end

  test "rejects the former filter option even on a unique relationship" do
    error =
      assert_dsl_error do
        defposts do
          relationships do
            has_one :item, Item, destination_attribute: :id
          end

          actions do
            update :clear do
              change destroy_related(:item, filter: true)
            end
          end
        end
      end

    assert error.message =~ "unknown options [:filter]"
  end

  test "rejects a non-unique has_many lookup" do
    error =
      assert_dsl_error do
        defposts do
          relationships do
            has_many :items, Item, destination_attribute: :owner_id
          end

          actions do
            update :clear do
              change destroy_related(:items)
            end
          end
        end
      end

    assert error.message =~ "primary key or unconditional identity"
  end

  test "rejects unknown relationships" do
    error =
      assert_dsl_error do
        defposts do
          actions do
            update :clear do
              change destroy_related(:missing)
            end
          end
        end
      end

    assert error.message =~ "No such relationship :missing"
  end

  test "suggests the join relationship for many-to-many destinations" do
    error =
      assert_dsl_error do
        defposts do
          relationships do
            many_to_many :viewers, Item do
              through Item
              source_attribute_on_join_resource :owner_id
              destination_attribute_on_join_resource :viewer_id
            end
          end

          actions do
            update :clear do
              change destroy_related(:viewers)
            end
          end
        end
      end

    assert error.message =~ ":viewers_join_assoc"
  end

  test "rejects destination actions that need input" do
    error =
      assert_dsl_error do
        defposts do
          relationships do
            has_many :items, Item, destination_attribute: :owner_id
          end

          actions do
            update :clear do
              change destroy_related(:items, action: :with_reason)
            end
          end
        end
      end

    assert error.message =~ "requires arguments [:reason]"
  end
end
