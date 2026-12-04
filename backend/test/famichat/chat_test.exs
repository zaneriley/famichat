defmodule Famichat.ChatTest do
  use Famichat.DataCase

  alias Famichat.Chat
  alias Famichat.Repo

  import Famichat.ChatFixtures
  alias Famichat.Accounts.{CommunityScope, HouseholdMembership}

  describe "users" do
    alias Famichat.Accounts.User

    @invalid_attrs %{username: nil}

    test "list_users/0 returns all users" do
      user = user_fixture()
      users = Chat.list_users()
      assert Enum.any?(users, fn u -> u.id == user.id end)
    end

    test "get_user!/1 returns the user with given id" do
      user = user_fixture()
      assert Chat.get_user!(user.id) == user
    end

    test "create_user/1 with valid data creates a user" do
      family = family_fixture()

      valid_attrs = %{
        username: "some username",
        email: "some_email@example.com",
        family_id: family.id,
        role: :member
      }

      assert {:ok, %User{} = user} = Chat.create_user(valid_attrs)
      assert user.community_id == family.community_id
      assert user.username == "some username"
      assert user.email == "some_email@example.com"

      membership =
        Repo.get_by!(HouseholdMembership,
          user_id: user.id,
          family_id: family.id
        )

      assert membership.role == :member
    end

    test "create_user/1 with invalid data returns error changeset" do
      assert {:error, %Ecto.Changeset{}} = Chat.create_user(@invalid_attrs)
    end

    test "update_user/2 with valid data updates the user" do
      user = user_fixture()
      update_attrs = %{username: "some updated username"}

      assert {:ok, %User{} = user} = Chat.update_user(user, update_attrs)
      assert user.username == "some updated username"
    end

    test "update_user/2 with invalid data returns error changeset" do
      user = user_fixture()

      assert {:error, %Ecto.Changeset{}} =
               Chat.update_user(user, @invalid_attrs)

      assert user == Chat.get_user!(user.id)
    end

    test "delete_user/1 deletes the user" do
      user = user_fixture()
      assert {:ok, %User{}} = Chat.delete_user(user)
      assert_raise Ecto.NoResultsError, fn -> Chat.get_user!(user.id) end
    end

    test "change_user/1 returns a user changeset" do
      user = user_fixture()
      assert %Ecto.Changeset{} = Chat.change_user(user)
    end
  end

  describe "families" do
    test "create_family/1 assigns the hidden default community scope" do
      assert {:ok, family} = Chat.create_family(%{name: unique_family_name()})

      assert family.community_id == CommunityScope.default_id()
    end
  end

  describe "list_conversations" do
    alias Famichat.Chat.Conversation

    setup do
      family = family_fixture()
      user1 = user_fixture(family_id: family.id)
      user2 = user_fixture(family_id: family.id)
      user3 = user_fixture(family_id: family.id)

      # Generate a direct key for direct conversations
      direct_key =
        Conversation.compute_direct_key(user1.id, user2.id, family.id)

      conv1 =
        conversation_fixture(%{
          family_id: family.id,
          conversation_type: :direct,
          direct_key: direct_key
        })

      conv2 =
        conversation_fixture(%{
          family_id: family.id,
          conversation_type: :group,
          metadata: %{
            "name" => "Test Group"
          }
        })

      conv3 =
        conversation_fixture(%{
          family_id: family.id,
          conversation_type: :family,
          metadata: %{
            "name" => "Family Chat"
          }
        })

      %{
        family: family,
        user1: user1,
        user2: user2,
        user3: user3,
        conv1: conv1,
        conv2: conv2,
        conv3: conv3
      }
    end

    # The direct and group fixtures make their own members; user1 belongs
    # only to the family conversation.
    test "list_conversations/1 lists only the conversations I am in", %{
      user1: user,
      conv1: conv1,
      conv2: conv2,
      conv3: conv3
    } do
      ids = user.id |> Chat.list_conversations() |> Enum.map(& &1.id)
      assert conv3.id in ids
      refute conv1.id in ids
      refute conv2.id in ids
    end

    test "list_conversations/2 preloads associations", %{user1: user} do
      conversations =
        Chat.list_conversations(user.id, preload: [:messages])

      assert is_list(hd(conversations).messages)
    end
  end
end
