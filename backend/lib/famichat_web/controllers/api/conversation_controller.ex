defmodule FamichatWeb.API.ConversationController do
  use FamichatWeb, :controller

  alias Famichat.Auth.Identity
  alias Famichat.Chat

  require Logger

  def create(conn, %{"participant_id" => raw_id}) do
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
            create_direct(conn, current_user_id, participant_id)
        end
    end
  end

  def create(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{error: %{code: "invalid_parameters"}})
  end

  defp create_direct(conn, current_user_id, participant_id) do
    case Chat.create_direct_conversation(current_user_id, participant_id) do
      {:ok, conversation} ->
        conn
        |> put_status(:created)
        |> json(%{
          conversation_id: conversation.id,
          conversation_type: Atom.to_string(conversation.conversation_type)
        })

      {:error, reason} ->
        Logger.warning(
          "[ConversationController] create failed: #{inspect(reason)}"
        )

        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: %{code: "create_failed"}})
    end
  end
end
