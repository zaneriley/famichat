defmodule FamichatWeb.MessagingDispatch do
  @moduledoc false

  alias Famichat.Accounts.User
  alias Famichat.Chat.{Message, MessageRateLimiter, MessageService}
  alias Famichat.Chat

  @spec send_message(map(), Ecto.UUID.t()) :: {:ok, map()} | {:error, any()}
  def send_message(message_params, device_id) do
    case send_message_once(message_params, device_id) do
      {:ok, payload, _status} -> {:ok, payload}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Stores a message and builds its broadcast payload.

  The third element is `:duplicate` when the sender already sent this
  `:client_message_id`. Then nothing was written, the payload is that of the
  stored message, and the caller must not broadcast it again.
  """
  @spec send_message_once(map(), Ecto.UUID.t()) ::
          {:ok, map(), :new | :duplicate} | {:error, any()}
  def send_message_once(message_params, device_id) do
    with :ok <- MessageRateLimiter.check(message_params, device_id),
         {:ok, %Message{} = message, status} <-
           MessageService.send_message_once(message_params) do
      # Preload sender here so build_broadcast_payload can include sender_name
      # without a separate DB query. This is a web-layer concern (presentation
      # data for notifications), not a Chat domain concern.
      message = Chat.preload_sender(message)
      {:ok, build_broadcast_payload(message, device_id), status}
    else
      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec build_broadcast_payload(Message.t(), Ecto.UUID.t()) :: map()
  def build_broadcast_payload(%Message{} = message, device_id) do
    sender_name =
      case message.sender do
        %User{username: username} when is_binary(username) -> username
        _ -> nil
      end

    %{
      "message_id" => message.id,
      "body" => message.content,
      "user_id" => message.sender_id,
      "device_id" => device_id,
      "sender_name" => sender_name,
      "message_seq" => message.message_seq,
      "inserted_at" => DateTime.to_iso8601(message.inserted_at),
      "client_message_id" => message.client_message_id
    }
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
      "user_id" => message.sender_id,
      "device_id" => message.sender_device_id,
      "message_seq" => message.message_seq,
      "epoch" => message.epoch,
      "ciphertext" => Base.encode64(message.ciphertext),
      "client_message_id" => message.client_message_id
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
