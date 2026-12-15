defmodule FamichatWeb.API.ChatReadController do
  use FamichatWeb, :controller

  alias Famichat.Auth.FamilyMembers
  alias Famichat.Chat

  alias Famichat.Chat.{
    Conversation,
    ConversationMember,
    Membership,
    MessageService
  }

  def index_me_conversations(
        %{assigns: %{current_user_id: user_id}} = conn,
        _params
      ) do
    conversations = conversations_with_names(user_id)

    conversation_ids = Enum.map(conversations, & &1.id)

    # Batch-load summaries, estimates and my member rows: three queries, not N+1.
    summaries = Chat.conversation_summaries(conversation_ids)
    estimates = Chat.unread_estimates(user_id, conversation_ids)
    mine = Membership.mine(user_id, conversation_ids)

    data =
      conversations
      |> in_my_order(mine, summaries)
      |> Enum.map(fn conversation ->
        conversation
        |> present_conversation(
          user_id,
          Map.get(summaries, conversation.id, %{}),
          Map.get(estimates, conversation.id, 0)
        )
        |> Map.put(
          "my_settings",
          ConversationMember.settings(mine[conversation.id])
        )
      end)

    json(conn, %{data: data})
  end

  defp conversations_with_names(user_id) do
    conversations = Chat.list_conversations(user_id, preload: [:members])

    names =
      FamilyMembers.family_names(
        Enum.uniq(Enum.map(conversations, & &1.family_id))
      )

    Enum.map(conversations, &with_names(&1, names))
  end

  defp with_names(conversation, names) do
    scoped = Map.get(names, conversation.family_id, %{})

    people =
      Enum.map(conversation.members, &%{id: &1.id, username: scoped[&1.id]})

    %{conversation | members: people}
  end

  def index_messages(%{assigns: %{current_user_id: user_id}} = conn, params) do
    case MessageService.get_conversation_messages_page(
           params["id"],
           user_id,
           limit: params["limit"],
           offset: params["offset"],
           after: params["after"],
           preload: []
         ) do
      {:ok, %{messages: messages, has_more: has_more, next_cursor: next_cursor}} ->
        json(conn, %{
          data: Enum.map(messages, &present_message/1),
          meta: %{has_more: has_more, next_cursor: next_cursor}
        })

      {:error, {:invalid_pagination, changeset}} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{
          error: %{code: "invalid_pagination"},
          details: format_changeset_errors(changeset)
        })

      {:error, :not_found} ->
        not_found(conn)
    end
  end

  # Pinned first (CNV-10), then newest activity (CNV-05). A conversation the
  # person left between the queries has no member row and is left out.
  defp in_my_order(conversations, mine, summaries) do
    conversations
    |> Enum.filter(&Map.has_key?(mine, &1.id))
    |> Enum.sort_by(&{mine[&1.id].pinned, activity(&1, summaries)}, :desc)
  end

  # Microseconds of the last message, or of the last change to the row.
  defp activity(conversation, summaries) do
    case Map.get(summaries, conversation.id) do
      %{last_message_at: %DateTime{} = at} -> at
      _ -> conversation.updated_at
    end
    |> DateTime.to_unix(:microsecond)
  end

  defp present_conversation(
         %Conversation{} = conversation,
         current_user_id,
         summary,
         unread_count
       ) do
    usernames = participant_usernames(conversation)
    last_message_at = Map.get(summary, :last_message_at)
    latest_message_seq = Map.get(summary, :latest_message_seq, 0)

    %{
      "id" => conversation.id,
      "conversation_type" => Atom.to_string(conversation.conversation_type),
      "title" => conversation_title(conversation, usernames, current_user_id),
      "participant_usernames" => usernames,
      "updated_at" => DateTime.to_iso8601(conversation.updated_at),
      "last_message_at" =>
        if(last_message_at, do: DateTime.to_iso8601(last_message_at), else: nil),
      # An estimate. Only the device can group encrypted file parts and revisions.
      "unread_count" => unread_count,
      "latest_message_seq" => latest_message_seq
    }
  end

  # The list query preloads the members, and a reader is one of them.
  defp participant_usernames(%Conversation{members: users})
       when is_list(users) do
    users
    |> Enum.map(& &1.username)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp conversation_title(
         %Conversation{conversation_type: :direct} = conversation,
         usernames,
         current_user_id
       ) do
    conversation
    |> direct_other_username(current_user_id)
    |> case do
      nil -> fallback_title(conversation, usernames)
      other_username -> other_username
    end
  end

  defp conversation_title(conversation, usernames, _current_user_id) do
    fallback_title(conversation, usernames)
  end

  defp fallback_title(
         %Conversation{conversation_type: :group, metadata: metadata},
         usernames
       ) do
    Map.get(metadata || %{}, "name") || Enum.join(usernames, ", ")
  end

  defp fallback_title(%Conversation{conversation_type: :family}, _usernames),
    do: "Family"

  defp fallback_title(%Conversation{conversation_type: :self}, _usernames),
    do: "My Notes"

  defp fallback_title(conversation, usernames) do
    case List.first(usernames) do
      nil -> String.capitalize(Atom.to_string(conversation.conversation_type))
      first -> first
    end
  end

  defp direct_other_username(conversation, current_user_id) do
    conversation.members
    |> List.wrap()
    |> Enum.find(fn user -> user.id != current_user_id end)
    |> case do
      nil -> nil
      other -> other.username
    end
  end

  # An application or commit row of the conversation log. The bytes are
  # base64. The shape of a plain row (the clause below) does not change.
  defp present_message(%{kind: kind} = message)
       when kind in [:application, :commit] do
    row = %{
      "id" => message.id,
      "kind" => Atom.to_string(kind),
      "sender_id" => message.sender_id,
      "sender_device_id" => message.sender_device_id,
      "message_seq" => message.message_seq,
      "epoch" => message.epoch,
      "ciphertext" => Base.encode64(message.ciphertext),
      "client_message_id" => message.client_message_id,
      "inserted_at" => DateTime.to_iso8601(message.inserted_at)
    }

    if kind == :commit do
      Map.merge(row, %{
        "welcome_device_ids" => message.welcome_device_ids,
        "removed_device_ids" => message.removed_device_ids
      })
    else
      row
    end
  end

  # A change to a group's members, written by the server (MEM-05).
  defp present_message(%{kind: :system} = message) do
    %{
      "id" => message.id,
      "kind" => "system",
      "event" => Atom.to_string(message.event),
      "subject_id" => message.subject_id,
      "sender_id" => message.sender_id,
      "message_seq" => message.message_seq,
      "inserted_at" => DateTime.to_iso8601(message.inserted_at)
    }
  end

  # An erased entry: its seq, time and client message id (ADR 014).
  defp present_message(%{kind: :tombstone} = message) do
    %{
      "id" => message.id,
      "kind" => "tombstone",
      "message_seq" => message.message_seq,
      "client_message_id" => message.client_message_id,
      "inserted_at" => DateTime.to_iso8601(message.inserted_at)
    }
  end

  defp present_message(message) do
    %{
      "id" => message.id,
      "kind" => "plain",
      "sender_id" => message.sender_id,
      "content" => message.content,
      "message_seq" => message.message_seq,
      "inserted_at" => DateTime.to_iso8601(message.inserted_at)
    }
  end

  defp format_changeset_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Enum.reduce(opts, msg, fn {key, value}, acc ->
        String.replace(acc, "%{#{key}}", to_string(value))
      end)
    end)
  end

  defp not_found(conn) do
    conn
    |> put_status(:not_found)
    |> json(%{error: %{code: "not_found"}})
  end
end
