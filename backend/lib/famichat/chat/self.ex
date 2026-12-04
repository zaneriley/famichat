defmodule Famichat.Chat.Self do
  @moduledoc """
  Actor-owned self conversation access and creation.

  This module is the single entrypoint for resolving a user's self conversation.
  """

  import Ecto.Query

  alias Famichat.Accounts.{HouseholdMembership, User}
  alias Famichat.Chat.{Conversation, ConversationMember}
  alias Famichat.Repo

  @spec get_or_create(Ecto.UUID.t()) ::
          {:ok, Conversation.t()}
          | {:error,
             :user_not_found
             | :not_in_family
             | :ambiguous_household
             | :lock_failed}
  def get_or_create(user_id) when is_binary(user_id) do
    with {:ok, _user} <- fetch_user(user_id),
         {:ok, family_id} <- family_id_for_user(user_id) do
      Repo.transact(fn -> locked_get_or_create(user_id, family_id) end)
    end
  end

  def get_or_create(_), do: {:error, :user_not_found}

  defp locked_get_or_create(user_id, family_id) do
    with :ok <- lock_user_scope(user_id),
         {:ok, conversation} <- resolve_or_create(user_id, family_id) do
      {:ok, Repo.preload(conversation, :explicit_users)}
    end
  end

  defp fetch_user(user_id) do
    case Repo.get(User, user_id) do
      %User{} = user -> {:ok, user}
      nil -> {:error, :user_not_found}
    end
  end

  defp family_id_for_user(user_id) do
    family_ids =
      from(m in HouseholdMembership,
        where: m.user_id == ^user_id,
        order_by: [asc: m.inserted_at, asc: m.family_id],
        limit: 2,
        select: m.family_id
      )
      |> Repo.all()

    case family_ids do
      [] -> {:error, :not_in_family}
      [family_id] -> {:ok, family_id}
      [_family_id_one, _family_id_two] -> {:error, :ambiguous_household}
    end
  end

  defp lock_user_scope(user_id) do
    case Repo.query("SELECT pg_advisory_xact_lock(hashtext($1))", [user_id]) do
      {:ok, _} -> :ok
      _ -> {:error, :lock_failed}
    end
  end

  defp resolve_or_create(user_id, family_id) do
    with {:ok, maybe_conversation} <- find_existing(user_id, family_id) do
      case maybe_conversation do
        %Conversation{} = conversation -> {:ok, conversation}
        nil -> create_self_conversation(user_id, family_id)
      end
    end
  end

  # The database allows one self conversation per person, with one member
  # (migration 20261204110000), so there is at most one row to find.
  defp find_existing(user_id, family_id) do
    conversation =
      Repo.one(
        from c in Conversation,
          join: m in ConversationMember,
          on: m.conversation_id == c.id,
          where:
            c.conversation_type == :self and c.family_id == ^family_id and
              m.user_id == ^user_id
      )

    {:ok, conversation}
  end

  defp create_self_conversation(user_id, family_id) do
    attrs = %{
      family_id: family_id,
      conversation_type: :self,
      metadata: %{}
    }

    with {:ok, conversation} <-
           %Conversation{}
           |> Conversation.create_changeset(attrs)
           |> Repo.insert(),
         {:ok, _participant} <-
           %ConversationMember{}
           |> ConversationMember.changeset(%{
             conversation_id: conversation.id,
             user_id: user_id
           })
           |> Repo.insert() do
      {:ok, conversation}
    end
  end
end
