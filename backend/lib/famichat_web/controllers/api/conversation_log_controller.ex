defmodule FamichatWeb.API.ConversationLogController do
  @moduledoc """
  What a client reads to catch up with a conversation, beside the log itself
  (`GET /api/v1/conversations/:id/messages`): the roster and its Welcomes.
  """
  use FamichatWeb, :controller

  alias Famichat.Chat.ConversationLog

  @doc """
  The current epoch and the roster of a conversation.

  GET /api/v1/conversations/:id/roster

  `security_epoch` is `null` while the conversation has no MLS group.
  `roster_version` only goes up. `group_orphaned` is true when no device of
  the MLS group is in the roster: a roster device may then start the group
  again with a new first commit.
  """
  def roster(
        %{assigns: %{current_user_id: user_id}} = conn,
        %{"id" => conversation_id}
      ) do
    case ConversationLog.state(conversation_id, user_id) do
      {:ok, state} -> json(conn, %{data: state})
      {:error, :not_found} -> not_found(conn)
    end
  end

  @doc """
  The Welcomes for the authenticated device in a conversation: the commit rows
  whose `welcome_device_ids` holds this device, in log order.

  GET /api/v1/conversations/:id/welcomes?after=<message_seq>
  """
  def welcomes(
        %{assigns: %{current_user_id: user_id, current_device_id: device_id}} =
          conn,
        %{"id" => conversation_id} = params
      ) do
    sender = %{user_id: user_id, device_id: device_id}

    with {:ok, after_seq} <- position(params["after"]),
         {:ok, rows} <-
           ConversationLog.welcomes(conversation_id, sender, after: after_seq) do
      json(conn, %{
        data: Enum.map(rows, &present_welcome/1),
        meta: %{next_cursor: next_cursor(rows)}
      })
    else
      {:error, :invalid_position} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{
          error: %{code: "invalid_pagination", details: %{after: "is invalid"}}
        })

      {:error, :device_not_active} ->
        conn
        |> put_status(:forbidden)
        |> json(%{error: %{code: "device_not_active"}})

      {:error, :not_found} ->
        not_found(conn)
    end
  end

  defp present_welcome(row) do
    %{
      message_id: row.id,
      message_seq: row.message_seq,
      epoch: row.epoch,
      sender_id: row.sender_id,
      sender_device_id: row.sender_device_id,
      welcome: Base.encode64(row.welcome),
      inserted_at: DateTime.to_iso8601(row.inserted_at)
    }
  end

  defp next_cursor([]), do: nil
  defp next_cursor(rows), do: List.last(rows).message_seq

  defp position(value) when value in [nil, ""], do: {:ok, 0}

  defp position(value) when is_binary(value) do
    case Integer.parse(value) do
      {seq, ""} when seq >= 0 -> {:ok, seq}
      _ -> {:error, :invalid_position}
    end
  end

  defp position(_value), do: {:error, :invalid_position}

  defp not_found(conn) do
    conn
    |> put_status(:not_found)
    |> json(%{error: %{code: "not_found"}})
  end
end
