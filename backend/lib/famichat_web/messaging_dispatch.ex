defmodule FamichatWeb.MessagingDispatch do
  @moduledoc false

  alias Famichat.Accounts.User
  alias Famichat.Chat.{Message, MessageRateLimiter, MessageService}
  alias Famichat.Chat

  @encryption_metadata_fields ~w(version_tag encryption_flag key_id)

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
    encryption_metadata =
      message
      |> Map.get(:metadata, %{})
      |> Map.get("encryption", %{})
      |> Map.take(@encryption_metadata_fields)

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
    |> Map.merge(encryption_metadata)
  end
end
