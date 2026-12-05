defmodule Famichat.Chat.Self do
  @moduledoc """
  Actor-owned self conversation access and creation.

  This module is the single entrypoint for resolving a user's self conversation.
  """

  import Ecto.Query

  alias Famichat.Accounts.{FamilyContext, User}
  alias Famichat.Chat.{Conversation, Membership}
  alias Famichat.Repo

  @spec get_or_create(Ecto.UUID.t()) ::
          {:ok, Conversation.t()}
          | {:error,
             :user_not_found
             | :not_in_family
             | :lock_failed}
  def get_or_create(user_id) when is_binary(user_id) do
    with {:ok, _user} <- fetch_user(user_id) do
      Repo.transact(fn -> locked_get_or_create(user_id) end)
    end
  end

  def get_or_create(_), do: {:error, :user_not_found}

  defp locked_get_or_create(user_id) do
    with :ok <- lock_user_scope(user_id),
         {:ok, conversation} <- resolve_or_create(user_id) do
      {:ok, Repo.preload(conversation, :members)}
    end
  end

  defp fetch_user(user_id) do
    case Repo.get(User, user_id) do
      %User{} = user -> {:ok, user}
      nil -> {:error, :user_not_found}
    end
  end

  defp lock_user_scope(user_id) do
    case Repo.query("SELECT pg_advisory_xact_lock(hashtext($1))", [user_id]) do
      {:ok, _} -> :ok
      _ -> {:error, :lock_failed}
    end
  end

  # The database allows one self conversation per person, with one member
  # (migration 20261204110000), so there is at most one to find. A new one
  # goes in the person's active family (FamilyContext: the last used).
  defp resolve_or_create(user_id) do
    existing =
      Repo.one(
        from c in Membership.for_user(user_id),
          where: c.conversation_type == :self
      )

    case existing do
      %Conversation{} = conversation -> {:ok, conversation}
      nil -> create_in_active_family(user_id)
    end
  end

  defp create_in_active_family(user_id) do
    case FamilyContext.resolve(user_id) do
      {:ok, family, _how} -> create_self_conversation(user_id, family.id)
      {:error, :no_family} -> {:error, :not_in_family}
    end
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
         {:ok, _member} <- Membership.insert(conversation.id, user_id) do
      {:ok, conversation}
    end
  end
end
