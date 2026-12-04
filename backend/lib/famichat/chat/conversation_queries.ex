defmodule Famichat.Chat.ConversationQueries do
  @moduledoc false

  import Ecto.Query

  alias Famichat.Accounts.User
  alias Famichat.Chat.{Conversation, ConversationMember}

  @type membership_query :: Ecto.Query.t()
  @type conversations_query :: Ecto.Query.t()

  @doc "Returns a composable query for the members of `conversation`."
  @spec members(Conversation.t()) :: membership_query()
  def members(%Conversation{id: conversation_id}) do
    from u in User,
      join: p in ConversationMember,
      on: p.user_id == u.id,
      where: p.conversation_id == ^conversation_id
  end

  @doc "Returns a composable query of the conversations the user is a member of."
  @spec for_user(Ecto.UUID.t()) :: conversations_query()
  def for_user(user_id) do
    from c in Conversation,
      join: p in ConversationMember,
      on: p.conversation_id == c.id,
      where: p.user_id == ^user_id
  end
end
