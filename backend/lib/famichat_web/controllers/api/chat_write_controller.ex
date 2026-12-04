defmodule FamichatWeb.API.ChatWriteController do
  use FamichatWeb, :controller

  alias Famichat.Chat.{
    Conversation,
    ConversationLog,
    Membership,
    Message,
    MessageRateLimiter
  }

  alias Famichat.Chat
  alias FamichatWeb.MessagingDispatch

  @doc """
  Canonical production message send endpoint.

  POST /api/v1/conversations/:id/messages

  Without `kind` (or with `kind: "plain"`) the request is a plain text message
  with `body`, as before.

  With `kind: "application"` or `kind: "commit"` the request appends an MLS
  message to the conversation log:

    * `ciphertext` - the MLSMessage bytes, base64
    * `client_message_id` - chosen by the device; a repeat returns the stored
      row with status 200 and inserts nothing
    * for a commit: `welcome` (base64), `welcome_device_ids`,
      `removed_device_ids`; the first commit of a conversation also has
      `group_info` (base64), the GroupInfo of epoch 0 with the ratchet tree.
      So does the first commit of a group that starts again, which is
      allowed only while the group is orphaned (`group_orphaned`).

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
         :ok <- check_rate(conversation_id, sender),
         {:ok, row, outcome} <-
           ConversationLog.append(conversation_id, sender, entry) do
      %Conversation{} =
        conversation = Chat.get_conversation(row.conversation_id)

      topic = topic_for(conversation, user_id)
      payload = MessagingDispatch.log_entry_payload(row)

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

  def create_message(conn, %{"kind" => kind})
      when kind not in [nil, "plain"] do
    conn
    |> put_status(:unprocessable_entity)
    |> json(error_payload("invalid_request", details: %{"kind" => "unknown"}))
  end

  def create_message(
        %{assigns: %{current_user_id: user_id, current_device_id: device_id}} =
          conn,
        %{"id" => conversation_id} = params
      ) do
    with {:ok, body} <- normalize_body(params),
         {:ok, client_message_id} <- cast_client_message_id(params),
         {:ok, conversation} <- fetch_conversation(conversation_id, user_id),
         {:ok, payload, status} <-
           send_message(
             conversation.id,
             user_id,
             device_id,
             body,
             client_message_id
           ) do
      topic = topic_for(conversation, user_id)

      # A repeated client message id was broadcast when it was first stored.
      if status == :new do
        FamichatWeb.Endpoint.broadcast!(topic, "new_msg", payload)
      end

      conn
      |> put_status(if(status == :new, do: :created, else: :ok))
      |> json(%{
        data: %{
          topic: topic,
          event_name: "new_msg",
          payload: payload
        }
      })
    else
      {:error, :validation, details} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(error_payload("invalid_request", details: details))

      {:error, :not_found} ->
        conn
        |> put_status(:not_found)
        |> json(error_payload("not_found"))

      {:error, :message_too_large} ->
        conn
        |> put_status(413)
        |> json(
          error_payload("message_too_large",
            details: %{max_bytes: Message.max_content_bytes()}
          )
        )

      {:error, :rate_limited, retry_in} ->
        conn
        |> put_resp_header("retry-after", Integer.to_string(retry_in))
        |> put_status(:too_many_requests)
        |> json(error_payload("rate_limited", details: %{retry_in: retry_in}))

      {:error, :closed} ->
        closed(conn)

      # The conversation has an MLS group and takes no plain text.
      {:error, :stale} ->
        case ConversationLog.state(conversation_id, user_id) do
          {:ok, state} ->
            stale(conn, state)

          {:error, :not_found} ->
            conn
            |> put_status(:not_found)
            |> json(error_payload("not_found"))
        end
    end
  end

  # A closed group takes no new entry (CNV-11). The answer is final: a
  # client does not send again.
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
         removed_device_ids: params["removed_device_ids"] || []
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

  # The same send limits as plain text messages.
  defp check_rate(conversation_id, %{user_id: user_id, device_id: device_id}) do
    MessageRateLimiter.check(
      %{sender_id: user_id, conversation_id: conversation_id},
      device_id
    )
  end

  defp normalize_body(params) do
    case Map.get(params, "body") do
      body when is_binary(body) ->
        trimmed = String.trim(body)

        if trimmed == "" do
          {:error, :validation, %{"body" => "must be a non-empty string"}}
        else
          {:ok, trimmed}
        end

      _ ->
        {:error, :validation, %{"body" => "must be a non-empty string"}}
    end
  end

  defp fetch_conversation(conversation_id, user_id) do
    case Ecto.UUID.cast(conversation_id) do
      {:ok, _uuid} -> Membership.fetch(conversation_id, user_id)
      :error -> {:error, :validation, %{"id" => "must be a valid UUID"}}
    end
  end

  # Optional on a plain message. With it, a retry returns the stored message
  # (MSG-02); without it, every request is a new message.
  defp cast_client_message_id(%{"client_message_id" => value})
       when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} ->
        {:ok, uuid}

      :error ->
        {:error, :validation, %{"client_message_id" => "must be a UUID"}}
    end
  end

  defp cast_client_message_id(%{"client_message_id" => nil}), do: {:ok, nil}

  defp cast_client_message_id(%{"client_message_id" => _other}),
    do: {:error, :validation, %{"client_message_id" => "must be a UUID"}}

  defp cast_client_message_id(_params), do: {:ok, nil}

  defp send_message(
         conversation_id,
         user_id,
         device_id,
         body,
         client_message_id
       ) do
    %{sender_id: user_id, conversation_id: conversation_id, content: body}
    |> put_client_message_id(client_message_id)
    |> MessagingDispatch.send_message_once(device_id)
    |> map_send_error()
  end

  defp put_client_message_id(params, nil), do: params

  defp put_client_message_id(params, client_message_id),
    do: Map.put(params, :client_message_id, client_message_id)

  defp map_send_error({:ok, payload, status}), do: {:ok, payload, status}
  defp map_send_error({:error, :not_member}), do: {:error, :not_found}

  defp map_send_error({:error, :conversation_not_found}),
    do: {:error, :not_found}

  defp map_send_error({:error, reason}) when reason in [:stale, :closed],
    do: {:error, reason}

  defp map_send_error({:error, %Ecto.Changeset{} = changeset}) do
    if message_too_large_changeset?(changeset) do
      {:error, :message_too_large}
    else
      {:error, :validation, %{"body" => "must be a non-empty string"}}
    end
  end

  defp map_send_error({:error, {:rate_limited, retry_in}})
       when is_integer(retry_in) and retry_in > 0 do
    {:error, :rate_limited, retry_in}
  end

  defp map_send_error({:error, {:missing_fields, _missing}}),
    do: {:error, :validation, %{"body" => "must be a non-empty string"}}

  defp map_send_error({:error, _reason}),
    do: {:error, :validation, %{"request" => "unable to send message"}}

  defp topic_for(%Conversation{conversation_type: :self}, user_id),
    do: "message:self:#{user_id}"

  defp topic_for(%Conversation{} = conversation, _user_id),
    do: "message:#{conversation.conversation_type}:#{conversation.id}"

  defp message_too_large_changeset?(changeset) do
    Enum.any?(changeset.errors, fn
      {:content, {_message, opts}} ->
        Keyword.get(opts, :validation) == :length and
          Keyword.get(opts, :kind) == :max

      _ ->
        false
    end)
  end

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
