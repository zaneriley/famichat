defmodule FamichatWeb.API.MessageController do
  @moduledoc """
  One message of a conversation. `DELETE` unsends it (MSG-09).
  """
  use FamichatWeb, :controller

  alias Famichat.Chat
  alias Famichat.Chat.MessageService
  alias FamichatWeb.{MessageChannel, MessagingDispatch}

  @refusals %{
    not_found: {:not_found, "not_found"},
    not_sender: {:forbidden, "not_sender"},
    not_a_message: {:unprocessable_entity, "not_a_message"}
  }

  @doc """
  DELETE /api/v1/conversations/:id/messages/:message_id (MSG-09).

  Unsends my message for everyone: the server erases its bytes and keeps a
  tombstone at its seq, and tells the conversation `entry_erased` with the
  tombstone: its seq and client message id. A repeat answers the same and
  changes nothing.
  """
  def delete(%{assigns: %{current_user_id: user_id}} = conn, %{
        "id" => conversation_id,
        "message_id" => message_id
      }) do
    case MessageService.unsend(user_id, conversation_id, message_id) do
      {:ok, tombstone} ->
        payload = MessagingDispatch.log_entry_payload(tombstone)

        conversation_id
        |> Chat.get_conversation()
        |> MessageChannel.topic(user_id)
        |> FamichatWeb.Endpoint.broadcast!("entry_erased", payload)

        json(conn, %{data: payload})

      {:error, reason} ->
        {status, code} = Map.fetch!(@refusals, reason)

        conn
        |> put_status(status)
        |> json(%{error: %{code: code}})
    end
  end
end
