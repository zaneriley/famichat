defmodule Famichat.Chat.ConversationSummary do
  @moduledoc """
  Read model for conversation inbox metadata.

  A row is inserted with its conversation. After that, only the
  assign_message_seq() trigger on messages changes it.
  """
  use Ecto.Schema

  @primary_key false
  schema "conversation_summaries" do
    belongs_to :conversation, Famichat.Chat.Conversation,
      foreign_key: :conversation_id,
      type: :binary_id,
      primary_key: true

    field :latest_message_seq, :integer, default: 0
    field :last_message_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end
end
