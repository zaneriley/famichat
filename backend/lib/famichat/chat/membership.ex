defmodule Famichat.Chat.Membership do
  @moduledoc """
  The one way to ask who is in a conversation (lexicon: "conversation
  member"). Membership is a row in `conversation_members`, for every
  conversation type; the database keeps those rows correct (migrations
  20261204110000 and 20261205100000).

  A refusal emits `[:famichat, :conversation, :authorization_denied]`, so
  probes can be counted. Its metadata holds ids only.
  """

  import Ecto.Query

  alias Famichat.Accounts.User
  alias Famichat.Chat.{Conversation, ConversationMember, Message}
  alias Famichat.Repo

  @denied [:famichat, :conversation, :authorization_denied]

  @doc """
  Fetches a conversation for one of its members.

  An id that is not a UUID, a conversation that does not exist and a person
  who is not a member all give `{:error, :not_found}`, so that the answer does
  not say whether the conversation exists.
  """
  @spec fetch(term(), Ecto.UUID.t()) ::
          {:ok, Conversation.t()} | {:error, :not_found}
  def fetch(conversation_id, user_id) do
    with {:ok, conversation_id} <- Ecto.UUID.cast(conversation_id),
         %Conversation{} = conversation <-
           Repo.one(
             from c in for_user(user_id), where: c.id == ^conversation_id
           ) do
      {:ok, conversation}
    else
      nil ->
        deny(conversation_id, user_id)
        {:error, :not_found}

      :error ->
        {:error, :not_found}
    end
  end

  @doc "Returns `:ok` when the person is a member of the conversation."
  @spec authorize(Conversation.t(), Ecto.UUID.t()) ::
          :ok | {:error, :not_member}
  def authorize(%Conversation{id: conversation_id}, user_id) do
    if Repo.exists?(
         from m in ConversationMember,
           where:
             m.conversation_id == ^conversation_id and m.user_id == ^user_id
       ) do
      :ok
    else
      deny(conversation_id, user_id)
      {:error, :not_member}
    end
  end

  @doc "Returns a composable query for the members of `conversation`."
  @spec members(Conversation.t()) :: Ecto.Query.t()
  def members(%Conversation{id: conversation_id}) do
    from u in User,
      join: m in ConversationMember,
      on: m.user_id == u.id,
      where: m.conversation_id == ^conversation_id
  end

  @doc "Returns a composable query of the conversations the person is a member of."
  @spec for_user(Ecto.UUID.t()) :: Ecto.Query.t()
  def for_user(user_id) do
    from c in Conversation,
      join: m in ConversationMember,
      on: m.conversation_id == c.id,
      where: m.user_id == ^user_id
  end

  @doc """
  Returns a composable query for the messages of a conversation that the
  person may read: none when they are not a member, and from their
  `joined_seq` on when they are (MEM-06). Every read of messages for a
  person goes through this query; `MessageReadBoundaryTest` checks it.
  """
  @spec messages(Ecto.UUID.t(), Ecto.UUID.t()) :: Ecto.Query.t()
  def messages(conversation_id, user_id) do
    from msg in Message,
      join: m in ConversationMember,
      on:
        m.conversation_id == msg.conversation_id and m.user_id == ^user_id and
          msg.message_seq >= m.joined_seq,
      where: msg.conversation_id == ^conversation_id
  end

  defp deny(conversation_id, user_id) do
    :telemetry.execute(@denied, %{count: 1}, %{
      conversation_id: conversation_id,
      user_id: user_id,
      reason: :not_member
    })
  end
end
