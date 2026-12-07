defmodule FamichatWeb.API.ChatWriteController do
  use FamichatWeb, :controller

  alias Famichat.Chat.{Conversation, ConversationLog, MessageRateLimiter}

  alias Famichat.Chat
  alias FamichatWeb.API.MessageController

  @doc """
  Canonical production message send endpoint.

  POST /api/v1/conversations/:id/messages

  The request appends an MLS message to the conversation log. `kind` is
  `"application"` (an encrypted message) or `"commit"`. The server takes no
  text: any other request gets 422.

    * `ciphertext` - the MLSMessage bytes, base64
    * `client_message_id` - chosen by the device; a repeat returns the stored
      row with status 200 and inserts nothing
    * for a commit: `welcome` (base64), `welcome_device_ids`,
      `removed_device_ids`; the first commit of a conversation also has
      `group_info` (base64), the GroupInfo of epoch 0 with the ratchet tree.
      So does the first commit of a group that starts again, which is
      allowed only while the group is orphaned (`group_orphaned`).
    * for a message with an attachment: `blob_ids`, a list of one blob id
      made by this device in this conversation, with every segment uploaded
      (ATT-01). The message and the tie are one step; a blob that cannot be
      tied gets 422 and stores no message.
    * for a follow (the display copy or the file that comes after a photo
      message, ATT-10): also `follows`, the `client_message_id` of that
      message. Its blobs then tie to that message, so unsend of the message
      erases them too. The message must be live and sent by this device;
      otherwise 422.

  A message or commit for an old epoch gets 409 `stale`, with the current
  epoch, the roster, its `roster_version` and `group_orphaned`.
  """
  def create_message(
        %{assigns: %{current_user_id: user_id, current_device_id: device_id}} =
          conn,
        %{"id" => conversation_id, "kind" => kind} = params
      )
      when kind in ["application", "commit"] do
    sender = %{user_id: user_id, device_id: device_id}

    with {:ok, entry} <- log_entry(params),
         :ok <- check_rate(conversation_id, sender, entry),
         {:ok, row, outcome} <-
           ConversationLog.append(conversation_id, sender, entry) do
      %Conversation{} =
        conversation = Chat.get_conversation(row.conversation_id)

      topic = topic_for(conversation, user_id)
      payload = MessageController.log_entry_payload(row)

      if outcome == :appended do
        FamichatWeb.Endpoint.broadcast!(topic, "new_msg", payload)
      end

      conn
      |> put_status(if(outcome == :appended, do: :created, else: :ok))
      |> json(%{
        data: %{
          topic: topic,
          event_name: "new_msg",
          payload: payload
        }
      })
    else
      {:error, :stale, state} ->
        stale(conn, state)

      {:error, {:invalid, field, reason}} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(
          error_payload("invalid_request",
            details: %{Atom.to_string(field) => Atom.to_string(reason)}
          )
        )

      {:error, {:too_large, field, max_bytes}} ->
        conn
        |> put_status(413)
        |> json(
          error_payload("message_too_large",
            details: %{field: field, max_bytes: max_bytes}
          )
        )

      {:error, :not_found} ->
        conn
        |> put_status(:not_found)
        |> json(error_payload("not_found"))

      {:error, :closed} ->
        closed(conn)

      {:error, reason}
      when reason in [:device_not_active, :device_not_enrolled] ->
        conn
        |> put_status(:forbidden)
        |> json(error_payload(Atom.to_string(reason)))

      {:error, {:rate_limited, retry_in}} ->
        conn
        |> put_resp_header("retry-after", Integer.to_string(retry_in))
        |> put_status(:too_many_requests)
        |> json(error_payload("rate_limited", details: %{retry_in: retry_in}))
    end
  end

  # The server takes no text: a message is an encrypted log entry.
  def create_message(conn, _params) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(error_payload("invalid_request", details: %{"kind" => "unknown"}))
  end

  defp closed(conn) do
    conn
    |> put_status(:conflict)
    |> json(error_payload("conversation_closed"))
  end

  # The one answer for anything sent for an old epoch. It carries what the
  # client needs to catch up: the current epoch, the roster and its version,
  # and whether the group is orphaned (`Famichat.Chat.ConversationLog`).
  defp stale(conn, state) do
    conn
    |> put_status(:conflict)
    |> json(error_payload("stale", details: state))
  end

  defp log_entry(params) do
    with {:ok, ciphertext} <- base64(params, "ciphertext", :required),
         {:ok, welcome} <- base64(params, "welcome", :optional),
         {:ok, group_info} <- base64(params, "group_info", :optional) do
      {:ok,
       %{
         kind: log_kind(params["kind"]),
         ciphertext: ciphertext,
         client_message_id: params["client_message_id"],
         welcome: welcome,
         group_info: group_info,
         welcome_device_ids: params["welcome_device_ids"] || [],
         removed_device_ids: params["removed_device_ids"] || [],
         blob_ids: params["blob_ids"] || [],
         follows: params["follows"]
       }}
    end
  end

  defp log_kind("application"), do: :application
  defp log_kind("commit"), do: :commit

  defp base64(params, field, presence) do
    case {Map.get(params, field), presence} do
      {nil, :optional} ->
        {:ok, nil}

      {value, _presence} when is_binary(value) and value != "" ->
        case Base.decode64(value) do
          {:ok, bytes} ->
            {:ok, bytes}

          :error ->
            {:error, {:invalid, String.to_existing_atom(field), :base64}}
        end

      _ ->
        {:error, {:invalid, String.to_existing_atom(field), :missing}}
    end
  end

  # A follow that ties blobs counts against the limits for the parts of
  # files (a movie's copy comes in up to 16 pieces); every other post
  # against the message limits.
  defp check_rate(
         conversation_id,
         %{user_id: user_id, device_id: device_id},
         entry
       ) do
    kind =
      if is_binary(entry.follows) and entry.blob_ids != [],
        do: :media,
        else: :message

    MessageRateLimiter.check(
      %{sender_id: user_id, conversation_id: conversation_id},
      device_id,
      kind
    )
  end

  defp topic_for(conversation, user_id),
    do: FamichatWeb.MessageChannel.topic(conversation, user_id)

  defp error_payload(code, opts \\ []) do
    base = %{error: %{code: code}}

    base
    |> maybe_put_error("message", Keyword.get(opts, :message))
    |> maybe_put_error("action", Keyword.get(opts, :action))
    |> maybe_put_error("details", Keyword.get(opts, :details))
  end

  defp maybe_put_error(payload, _key, nil), do: payload

  defp maybe_put_error(%{error: error} = payload, key, value) do
    %{payload | error: Map.put(error, key, value)}
  end
end
