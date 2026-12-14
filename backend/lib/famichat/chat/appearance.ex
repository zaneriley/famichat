defmodule Famichat.Chat.Appearance do
  @moduledoc """
  A shared appearance is an optional built-in style ID. A chat takes a
  snapshot on entry so another person's edit never interrupts reading.
  """

  import Ecto.Query

  alias Famichat.Accounts
  alias Famichat.Accounts.User
  alias Famichat.Chat.Conversation
  alias Famichat.Chat.Family
  alias Famichat.Chat.Family.Settings
  alias Famichat.Chat.Membership
  alias Famichat.Repo

  @styles ~w(meadow cutout homelab plain)
  @type choices :: %{
          community: String.t() | nil,
          family: String.t() | nil,
          group: String.t() | nil
        }

  @spec styles() :: [String.t()]
  def styles, do: @styles

  @spec resolve(choices()) :: String.t()
  def resolve(choices) do
    Enum.find(
      [choices.group, choices.family, choices.community],
      "meadow",
      &(&1 in @styles)
    )
  end

  @doc "The style each scope inherits from its parents, independent of child choices."
  @spec inherited(choices()) :: %{
          group: String.t(),
          family: String.t(),
          community: String.t()
        }
  def inherited(choices) do
    family = %{choices | group: nil}
    community = %{family | family: nil}

    %{
      group: resolve(family),
      family: resolve(community),
      community: resolve(%{community | community: nil})
    }
  end

  # The caller has selected a conversation through Membership.for_user/1.
  @spec choices(Conversation.t(), Family.t()) :: choices()
  def choices(%Conversation{} = chat, %Family{id: id} = family)
      when chat.family_id == id do
    %{
      community: style(Accounts.community_settings!(family.community_id)),
      family: style(family.settings),
      group: if(chat.conversation_type == :group, do: style(chat.metadata))
    }
  end

  defp style(%{"appearance" => id}) when id in @styles, do: id
  defp style(_), do: nil

  # Only the scope and the style come from the form. Derive all target IDs
  # from a current membership, and check authority again at write time.
  @spec save(Ecto.UUID.t(), Ecto.UUID.t(), String.t(), String.t()) ::
          {:ok, choices()} | {:error, :invalid | :forbidden}
  def save(actor, chat_id, scope, style)
      when scope in ~w(community family group) and
             (style in @styles or style == "") do
    Repo.transact(fn ->
      with {:ok, chat} <- Membership.fetch(chat_id, actor),
           %User{} = user <- Accounts.lock_active_user(actor, chat.community_id),
           :ok <- change(scope, user, chat, style) do
        {:ok,
         choices(
           Repo.get!(Conversation, chat.id),
           Settings.fetch!(chat.family_id)
         )}
      else
        _ -> {:error, :forbidden}
      end
    end)
  end

  def save(_, _, _, _), do: {:error, :invalid}

  defp change("community", user, _chat, style) do
    Accounts.update_community_settings(user, &put_style(&1, style))
  end

  defp change("family", user, chat, style) do
    Settings.update_as_admin(user.id, chat.family_id, &put_style(&1, style))
  end

  defp change("group", user, chat, style) do
    case Membership.as_admin(user.id, chat.id, &change_group(&1, style)) do
      {:ok, :ok} -> :ok
      error -> error
    end
  end

  # Recheck after acquiring the row lock in case a close raced us.
  defp change_group(group, style) do
    row =
      Repo.one!(
        from c in Conversation, where: c.id == ^group.id, lock: "FOR UPDATE"
      )

    if is_nil(row.closed_at) do
      metadata = put_style(row.metadata || %{}, style)
      row |> Ecto.Changeset.change(metadata: metadata) |> Repo.update!()
      {:ok, :ok}
    else
      {:error, :closed}
    end
  end

  defp put_style(settings, ""), do: Map.delete(settings, "appearance")
  defp put_style(settings, style), do: Map.put(settings, "appearance", style)
end
