defmodule Famichat.Chat.ConversationChangesetTest do
  use Famichat.DataCase

  alias Famichat.Chat.Conversation
  import Famichat.ChatFixtures

  describe "conversation changesets" do
    setup do
      family = family_fixture()
      user1 = user_fixture(%{family_id: family.id})
      user2 = user_fixture(%{family_id: family.id})

      {:ok, family: family, user1: user1, user2: user2}
    end

    test "create_changeset enforces required fields", %{family: family} do
      # Missing family_id
      changeset =
        Conversation.create_changeset(%Conversation{}, %{
          conversation_type: :direct
        })

      assert "can't be blank" in errors_on(changeset).family_id

      # Missing conversation_type still gets default :direct
      # but fails direct_key validation since direct conversations need a key
      changeset =
        Conversation.create_changeset(%Conversation{}, %{family_id: family.id})

      errors = errors_on(changeset)
      refute changeset.valid?
      assert errors[:direct_key] == ["must be set for direct conversations"]

      # Valid changeset for direct conversation
      changeset =
        Conversation.create_changeset(%Conversation{}, %{
          family_id: family.id,
          conversation_type: :direct,
          direct_key: "some-key"
        })

      assert changeset.valid?

      # Test with explicit nil conversation_type to verify it's required
      changeset =
        Conversation.create_changeset(%Conversation{}, %{
          family_id: family.id,
          conversation_type: nil
        })

      errors = errors_on(changeset)
      refute changeset.valid?
      assert errors[:conversation_type] == ["can't be blank"]
    end

    test "create_changeset validates direct conversation", %{family: family} do
      # Direct conversation without direct_key
      changeset =
        Conversation.create_changeset(%Conversation{}, %{
          family_id: family.id,
          conversation_type: :direct
        })

      assert "must be set for direct conversations" in errors_on(changeset).direct_key

      # Direct conversation with direct_key
      changeset =
        Conversation.create_changeset(%Conversation{}, %{
          family_id: family.id,
          conversation_type: :direct,
          direct_key: "some-unique-key"
        })

      assert changeset.valid?
    end

    test "create_changeset validates group conversation metadata", %{
      family: family
    } do
      # Group conversation without name
      changeset =
        Conversation.create_changeset(%Conversation{}, %{
          family_id: family.id,
          conversation_type: :group,
          metadata: %{}
        })

      assert "group conversations require a name" in errors_on(changeset).metadata

      # Group conversation with name
      changeset =
        Conversation.create_changeset(%Conversation{}, %{
          family_id: family.id,
          conversation_type: :group,
          metadata: %{"name" => "Test Group"}
        })

      assert changeset.valid?
    end

    test "update_changeset prevents changing conversation_type", %{
      family: family
    } do
      # Create a conversation first
      conversation =
        conversation_fixture(%{
          family_id: family.id,
          conversation_type: :direct
        })

      # Try to update the conversation_type
      changeset =
        Conversation.update_changeset(conversation, %{
          conversation_type: :group,
          metadata: %{"name" => "New Group"}
        })

      # Verify the conversation_type is not changed
      assert changeset.changes[:conversation_type] == nil

      # Verify other changes are applied
      assert changeset.changes[:metadata] == %{"name" => "New Group"}
    end

    test "update_changeset allows updating metadata", %{family: family} do
      conversation =
        conversation_fixture(%{
          family_id: family.id,
          conversation_type: :group,
          metadata: %{"name" => "Original Name"}
        })

      changeset =
        Conversation.update_changeset(conversation, %{
          metadata: %{"name" => "Updated Name"}
        })

      assert changeset.valid?
      assert changeset.changes.metadata == %{"name" => "Updated Name"}
    end
  end
end
