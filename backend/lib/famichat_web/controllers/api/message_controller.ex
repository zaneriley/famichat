defmodule FamichatWeb.API.MessageController do
  @moduledoc """
  One message of a conversation. `DELETE` unsends it (MSG-09). Owns the
  wire shape of an MLS log entry and of a tombstone (`log_entry_payload/1`).
  """
  use FamichatWeb, :controller

  alias Famichat.Chat
  alias Famichat.Chat.{Message, MessageService}
  alias FamichatWeb.MessageChannel

  @refusals %{
    not_found: {:not_found, "not_found"},
    not_sender: {:forbidden, "not_sender"},
    not_a_message: {:unprocessable_entity, "not_a_message"}
  }

  @doc """
  DELETE /api/v1/conversations/:id/messages/:seq (MSG-09).

  Unsends my message for everyone: the server erases its bytes and keeps a
  tombstone at its seq, and tells the conversation `entry_erased` with the
  tombstone: its seq and client message id. A repeat answers the same and
  changes nothing.
  """
  def delete(%{assigns: %{current_user_id: user_id}} = conn, %{
        "id" => conversation_id,
        "seq" => seq
      }) do
    case MessageService.unsend(user_id, conversation_id, seq) do
      {:ok, tombstone} ->
        payload = log_entry_payload(tombstone)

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

  @doc """
  The payload of an application or commit row of the conversation log, or
  of a tombstone. The bytes are base64. The Welcome of a commit is not in
  the payload: a device that finds its id in `welcome_device_ids` fetches it.

  A tombstone (ADR 014) keeps its client message id, so a device can end
  the outgoing message with that id (rule E3 of the client core). It is the
  `entry_erased` payload, and the answer to a retry of an erased entry.
  """
  @spec log_entry_payload(Message.t()) :: map()
  def log_entry_payload(%Message{kind: :tombstone} = message) do
    %{
      "message_id" => message.id,
      "kind" => "tombstone",
      "message_seq" => message.message_seq,
      "client_message_id" => message.client_message_id,
      "inserted_at" => DateTime.to_iso8601(message.inserted_at)
    }
  end

  def log_entry_payload(%Message{kind: kind} = message)
      when kind in [:application, :commit] do
    payload = %{
      "message_id" => message.id,
      "kind" => Atom.to_string(kind),
      "sender_id" => message.sender_id,
      "sender_device_id" => message.sender_device_id,
      "message_seq" => message.message_seq,
      "epoch" => message.epoch,
      "ciphertext" => Base.encode64(message.ciphertext),
      "client_message_id" => message.client_message_id,
      "inserted_at" => DateTime.to_iso8601(message.inserted_at)
    }

    case kind do
      :application ->
        payload

      :commit ->
        Map.merge(payload, %{
          "welcome_device_ids" => message.welcome_device_ids,
          "removed_device_ids" => message.removed_device_ids
        })
    end
  end
end
