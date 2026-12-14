defmodule Famichat.Chat.AppearanceTest do
  # Community appearance updates lock the singleton shared by other fixtures.
  use Famichat.DataCase, async: false

  alias Famichat.Auth.FamilyMembers
  alias Famichat.Chat.Appearance
  alias Famichat.Chat.ConversationService
  alias Famichat.ChatFixtures
  alias Famichat.Repo

  setup do
    family = ChatFixtures.family_fixture()
    admin = ChatFixtures.user_fixture(%{family_id: family.id, role: :admin})
    member = ChatFixtures.user_fixture(%{family_id: family.id})

    chat =
      ChatFixtures.conversation_fixture(%{
        conversation_type: :family,
        family: family
      })

    %{family: family, admin: admin, member: member, chat: chat}
  end

  test "every scope inherits past unset and unknown IDs" do
    known = ~w(meadow cutout homelab plain)
    assert Appearance.styles() == known
    values = [nil, "uninstalled" | known]

    for a <- values, b <- values, c <- values do
      expected =
        cond do
          c in known -> c
          b in known -> b
          a in known -> a
          true -> "meadow"
        end

      choices = %{community: a, family: b, group: c}
      assert Appearance.resolve(choices) == expected

      # Reset previews describe the parent even when a child overrides it.
      assert Appearance.inherited(choices) == %{
               group: Appearance.resolve(%{choices | group: nil}),
               family: Appearance.resolve(%{choices | group: nil, family: nil}),
               community: "meadow"
             }
    end
  end

  test "community, family and group reset independently without renaming a group",
       ctx do
    admin =
      ctx.admin
      |> Ecto.Changeset.change(community_admin: true)
      |> Repo.update!()

    {:ok, group} =
      ConversationService.create_group(ctx.member.id, ctx.family.id, "Garden", [
        admin.id
      ])

    assert {:ok, _} =
             Appearance.save(admin.id, ctx.chat.id, "community", "cutout")

    assert {:ok, _} =
             Appearance.save(admin.id, ctx.chat.id, "family", "homelab")

    assert {:error, _} = Appearance.save(admin.id, group.id, "group", "meadow")

    assert {:ok, choices} =
             Appearance.save(ctx.member.id, group.id, "group", "meadow")

    assert choices == %{community: "cutout", family: "homelab", group: "meadow"}

    assert {:ok, choices} =
             Appearance.save(ctx.member.id, group.id, "group", "")

    assert Appearance.resolve(choices) == "homelab"
    assert Repo.reload!(group).metadata == %{"name" => "Garden"}
    assert {:ok, choices} = Appearance.save(admin.id, ctx.chat.id, "family", "")
    assert Appearance.resolve(choices) == "cutout"

    assert {:ok, choices} =
             Appearance.save(admin.id, ctx.chat.id, "community", "")

    assert Appearance.resolve(choices) == "meadow"
  end

  test "rejects unrecognized IDs, arbitrary scopes, stale roles and unrelated chats",
       ctx do
    other = ChatFixtures.conversation_fixture(%{conversation_type: :family})
    id = ctx.admin.id
    assert {:error, _} = Appearance.save(id, other.id, "family", "plain")
    assert {:error, _} = Appearance.save(id, ctx.chat.id, "community", "plain")
    assert {:error, _} = Appearance.save(id, ctx.chat.id, "group", "plain")

    assert {:error, _} =
             Appearance.save(id, ctx.chat.id, "family", "url(unsafe)")

    assert {:error, _} = Appearance.save(id, ctx.chat.id, "local", "homelab")

    assert {:error, _} =
             Appearance.save(ctx.member.id, ctx.chat.id, "family", "plain")

    assert {:ok, _} = Appearance.save(id, ctx.chat.id, "family", "cutout")

    FamilyMembers.upsert_membership(
      ctx.member.id,
      ctx.family.id,
      :admin
    )

    FamilyMembers.upsert_membership(id, ctx.family.id, :member)
    assert {:error, _} = Appearance.save(id, ctx.chat.id, "family", "")
    assert Repo.reload!(ctx.family).settings["appearance"] == "cutout"
  end
end
