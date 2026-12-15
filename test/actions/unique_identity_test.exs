# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Test.Actions.UniqueIdentityTest do
  use ExUnit.Case, async: true

  alias Ash.Changeset
  alias Ash.Error.Changes.{InvalidAttribute, InvalidChanges}

  defmodule Account do
    use Ash.Resource, domain: Ash.Test.Domain, data_layer: Ash.DataLayer.Ets

    ets do
      private? true
    end

    def testing_identities, do: true

    attributes do
      uuid_primary_key :id
      attribute :org_id, :string
      attribute :email, :string, public?: true
      attribute :site, :string, public?: true
      attribute :handle, :string, public?: true
      attribute :active, :boolean, public?: true, default: true
    end

    multitenancy do
      strategy :attribute
      attribute :org_id
      global? true
    end

    identities do
      identity :unique_email, [:email], message: "Email taken"
      identity :unique_handle, [:site, :handle], nils_distinct?: false, all_tenants?: true
      identity :active_handle, [:handle], where: expr(active == true), field_names: [:username]
    end

    actions do
      default_accept :*
      defaults [:read, create: :*]

      create :register do
        validate unique_identity(:unique_email)
        validate unique_identity(:unique_handle), where: [present(:site)]
      end

      create :deferred do
        argument :address, :string
        change set_attribute(:email, arg(:address))

        validate unique_identity(:unique_email),
          before_action?: true,
          message: "Try another address"
      end

      create :upsert do
        upsert? true
        upsert_identity :unique_email
        upsert_fields [:handle]
        validate unique_identity(:unique_email)
      end

      update :edit do
        require_atomic? false
        validate unique_identity(:unique_email)
        validate unique_identity(:active_handle)
      end
    end
  end

  test "only opted-in actions check, using the identity message and a single field" do
    attrs = %{email: "taken@example.com"}
    Ash.create!(Account, attrs)
    assert Changeset.for_create(Account, :create, attrs).valid?

    assert [%InvalidAttribute{field: :email, message: "Email taken"}] =
             Changeset.for_create(Account, :register, attrs).errors
  end

  test "checks composite values including non-distinct nils and honors where" do
    Ash.create!(Account, %{site: "a"})

    assert [%InvalidChanges{fields: [:site, :handle], message: "has already been taken"}] =
             Changeset.for_create(Account, :register, %{site: "a"}).errors

    assert Changeset.for_create(Account, :register, %{site: "b"}).valid?
    Ash.create!(Account, %{})
    assert Changeset.for_create(Account, :register, %{}).valid?
  end

  test "matches within a tenant unless the identity spans all tenants" do
    attrs = %{email: "a@example.com", site: "a", handle: "one"}
    Ash.create!(Account, attrs, tenant: "first")
    email = Map.take(attrs, [:email])
    assert Changeset.for_create(Account, :register, email, tenant: "second").valid?

    assert [%InvalidAttribute{field: :email}] =
             Changeset.for_create(Account, :register, email, tenant: "first").errors

    assert [%InvalidChanges{fields: [:site, :handle]}] =
             Changeset.for_create(Account, :register, attrs, tenant: "second").errors
  end

  test "a deferred check uses the assigned value and action message" do
    account = Ash.create!(Account, %{email: "taken@example.com"})
    changeset = Changeset.for_create(Account, :deferred, %{address: account.email})
    assert changeset.valid?
    assert_raise Ash.Error.Invalid, ~r/Try another address/, fn -> Ash.create!(changeset) end
  end

  test "an upsert can match the target identity" do
    account = Ash.create!(Account, %{email: "taken@example.com"})
    updated = Ash.create!(Account, %{email: account.email, handle: "new"}, action: :upsert)
    assert updated.id == account.id
    assert updated.handle == "new"
  end

  test "edits ignore the current record but check conflicts with others" do
    first = Ash.create!(Account, %{email: "a@example.com", handle: "a"})
    second = Ash.create!(Account, %{email: "b@example.com", handle: "b"})
    assert Changeset.for_update(first, :edit, %{email: first.email, site: "new"}).valid?

    assert [%InvalidAttribute{field: :email}] =
             Changeset.for_update(first, :edit, %{email: second.email}).errors
  end

  test "a partial identity checks both the pending record and stored rows" do
    first = Ash.create!(Account, %{handle: "a", active: false})
    second = Ash.create!(Account, %{handle: "b", active: true})
    assert Changeset.for_update(second, :edit, %{handle: first.handle}).valid?
    assert Changeset.for_update(first, :edit, %{handle: second.handle}).valid?
    inactive = Ash.create!(Account, %{handle: "b", active: false})

    assert [%InvalidAttribute{field: :username}] =
             Changeset.for_update(inactive, :edit, %{active: true}).errors
  end
end
