defmodule FamichatWeb.API.ConversationController do
  use FamichatWeb, :controller

  alias Famichat.Accounts.FamilyContext
  alias Famichat.Auth.FamilyMembers
  alias Famichat.Auth.Identity
  alias Famichat.Chat

  alias Famichat.Chat.{
    Conversation,
    ConversationMember,
    ConversationService,
    Membership
  }

  require Logger

  def create(
        %{assigns: %{current_user_id: user_id}} = conn,
        %{"type" => "group", "name" => name} = params
      )
      when is_binary(name) and name != "" do
    member_ids = List.wrap(params["member_ids"])

    with {:ok, family_id} <- group_family(user_id, params["family_id"]),
         {:ok, conversation} <-
           ConversationService.create_group(
             user_id,
             family_id,
             name,
             member_ids
           ) do
      conn
      |> put_status(:created)
      |> json(present(conversation, user_id))
    else
      {:error, reason} -> refuse(conn, reason)
    end
  end

  def create(conn, %{"participant_id" => raw_id} = params) do
    current_user_id = conn.assigns[:current_user_id]

    # Cast first: the cast id is the canonical (lower case) form, so an id
    # sent in upper case is still the same person.
    participant_id =
      case Ecto.UUID.cast(raw_id) do
        {:ok, id} -> id
        :error -> :error
      end

    cond do
      participant_id == :error ->
        conn
        |> put_status(:bad_request)
        |> json(%{error: %{code: "invalid_participant_id"}})

      participant_id == current_user_id ->
        conn
        |> put_status(:forbidden)
        |> json(%{error: %{code: "cannot_create_with_self"}})

      true ->
        case Identity.fetch_user(participant_id) do
          {:error, :user_not_found} ->
            conn
            |> put_status(:not_found)
            |> json(%{error: %{code: "participant_not_found"}})

          {:ok, _participant} ->
            create_direct(
              conn,
              current_user_id,
              participant_id,
              params["family_id"]
            )
        end
    end
  end

  def create(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{error: %{code: "invalid_parameters"}})
  end

  @doc "GET /conversations/:id (CNV-06): name, members with roles, my role and my settings."
  def show(%{assigns: %{current_user_id: user_id}} = conn, %{"id" => id}) do
    case Membership.fetch(id, user_id) do
      {:ok, conversation} -> json(conn, present(conversation, user_id))
      {:error, reason} -> refuse(conn, reason)
    end
  end

  @doc "PATCH /conversations/:id {name} (CNV-07): rename a group."
  def update(%{assigns: %{current_user_id: actor}} = conn, params) do
    actor
    |> ConversationService.rename_group(params["id"], params["name"])
    |> reply(conn, actor, params["id"], :ok)
  end

  @doc "DELETE /conversations/:id (CNV-11): close a group."
  def close(%{assigns: %{current_user_id: actor}} = conn, %{"id" => id}) do
    actor
    |> ConversationService.close_group(id)
    |> reply(conn, actor, id, :ok)
  end

  @doc "PATCH /conversations/:id/settings (CNV-06): change my own settings."
  def update_settings(%{assigns: %{current_user_id: user_id}} = conn, params) do
    user_id
    |> Membership.update_settings(
      params["id"],
      Map.take(params, ["archived", "pinned", "muted_until"])
    )
    |> reply(conn, user_id, params["id"], :ok)
  end

  @doc "POST /conversations/:id/members (MEM-01)."
  def add_member(%{assigns: %{current_user_id: actor}} = conn, params) do
    actor
    |> Membership.add(params["id"], params["user_id"])
    |> reply(conn, actor, params["id"], :created)
  end

  @doc "DELETE /conversations/:id/members/:user_id (MEM-02)."
  def remove_member(%{assigns: %{current_user_id: actor}} = conn, params) do
    actor
    |> Membership.remove(params["id"], params["user_id"])
    |> reply(conn, actor, params["id"], :ok)
  end

  @doc "PUT /conversations/:id/members/:user_id {role} (MEM-04)."
  def update_member(%{assigns: %{current_user_id: actor}} = conn, params) do
    actor
    |> Membership.set_role(params["id"], params["user_id"], params["role"])
    |> reply(conn, actor, params["id"], :ok)
  end

  @doc "POST /conversations/:id/leave (MEM-03)."
  def leave(%{assigns: %{current_user_id: user_id}} = conn, %{"id" => id}) do
    case Membership.leave(user_id, id) do
      :ok -> send_resp(conn, :no_content, "")
      {:error, reason} -> refuse(conn, reason)
    end
  end

  # After a change, answer with the conversation as the actor now sees it.
  defp reply({:error, reason}, conn, _actor, _id, _status),
    do: refuse(conn, reason)

  defp reply(_ok, conn, actor, id, status) do
    {:ok, conversation} = Membership.fetch(id, actor)

    conn
    |> put_status(status)
    |> json(present(conversation, actor))
  end

  # No family named: the person's active family, as in the web app
  # (FamilyContext: the last used, Z 2026-12-05).
  defp group_family(user_id, nil) do
    case FamilyContext.resolve(user_id) do
      {:ok, family, _how} -> {:ok, family.id}
      {:error, :no_family} -> {:error, :not_in_family}
    end
  end

  defp group_family(_user_id, family_id) do
    case Ecto.UUID.cast(family_id) do
      {:ok, family_id} -> {:ok, family_id}
      :error -> {:error, :invalid}
    end
  end

  defp present(%Conversation{} = conversation, user_id) do
    members = Membership.list(conversation)

    names =
      Map.get(
        FamilyMembers.family_names([conversation.family_id]),
        conversation.family_id,
        %{}
      )

    me = Enum.find(members, &(&1.user_id == user_id))

    %{
      id: conversation.id,
      conversation_type: Atom.to_string(conversation.conversation_type),
      name: conversation.metadata["name"],
      closed_at: conversation.closed_at,
      # `me` is nil only if the person was removed after `fetch`.
      my_role: me && me.role,
      my_settings: me && ConversationMember.settings(me),
      members:
        Enum.map(members, fn m ->
          %{id: m.user_id, username: names[m.user_id], role: m.role}
        end)
    }
  end

  @refusals %{
    not_found: {:not_found, "not_found"},
    not_member: {:not_found, "member_not_found"},
    not_admin: {:forbidden, "not_admin"},
    not_a_group: {:unprocessable_entity, "not_a_group"},
    not_in_family: {:unprocessable_entity, "not_in_family"},
    already_member: {:conflict, "already_member"},
    last_admin: {:conflict, "last_admin"},
    closed: {:conflict, "conversation_closed"}
  }

  defp refuse(conn, reason) do
    {status, code} =
      Map.get(@refusals, reason, {:unprocessable_entity, "invalid_parameters"})

    conn
    |> put_status(status)
    |> json(%{error: %{code: code}})
  end

  defp create_direct(conn, current_user_id, participant_id, family_id) do
    with {:ok, scope} <- direct_scope(family_id),
         {:ok, conversation} <-
           Chat.create_direct_conversation(
             current_user_id,
             participant_id,
             scope
           ) do
      conn
      |> put_status(:created)
      |> json(%{
        conversation_id: conversation.id,
        conversation_type: Atom.to_string(conversation.conversation_type)
      })
    else
      {:error, reason} ->
        Logger.warning(
          "[ConversationController] create failed: #{inspect(reason)}"
        )

        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: %{code: "create_failed"}})

      :error ->
        refuse(conn, :invalid)
    end
  end

  defp direct_scope(nil), do: {:ok, nil}
  defp direct_scope(id), do: Ecto.UUID.cast(id)
end
