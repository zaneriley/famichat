defmodule Famichat.Chat.Appearance do
  @moduledoc """
  A shared appearance is an optional built-in style ID. A chat takes a
  snapshot on entry so another person's edit never interrupts reading.
  """

  import Ecto.Query
  alias Famichat.Accounts.{Community, FamilyMember, User}
  alias Famichat.Chat.{Conversation, Family, Membership}
  alias Famichat.Repo

  @styles ~w(meadow cutout homelab plain)
  def styles, do: @styles

  def resolve(choices) do
    Enum.find(
      [choices.group, choices.family, choices.community],
      "meadow",
      &(&1 in @styles)
    )
  end

  # The caller has selected a conversation through Membership.for_user/1.
  def choices(%Conversation{} = chat, %Family{id: id} = family)
      when chat.family_id == id do
    community = Repo.get!(Community, family.community_id)

    %{
      community: style(community.settings),
      family: style(family.settings),
      group: if(chat.conversation_type == :group, do: style(chat.metadata))
    }
  end

  defp style(%{"appearance" => id}) when id in @styles, do: id
  defp style(_), do: nil

  # Only the scope and the style come from the form. Derive all target IDs
  # from a current membership, and check authority again at write time.
  def save(actor, chat_id, scope, style)
      when scope in ~w(community family group) and
             (style in @styles or style == "") do
    Repo.transact(fn ->
      with {:ok, chat} <- Membership.fetch(chat_id, actor),
           %User{} = user <- active_user(actor, chat.community_id),
           :ok <- change(scope, user, chat, style) do
        {:ok,
         choices(
           Repo.get!(Conversation, chat.id),
           Repo.get!(Family, chat.family_id)
         )}
      else
        _ -> {:error, :forbidden}
      end
    end)
  end

  def save(_, _, _, _), do: {:error, :invalid}

  defp active_user(actor, community_id) do
    Repo.one(
      from u in User,
        where:
          u.id == ^actor and u.community_id == ^community_id and
            u.status == :active,
        lock: "FOR SHARE"
    )
  end

  defp change("community", %{community_admin: true}, chat, style) do
    put_style(Community, chat.community_id, :settings, style)
  end

  defp change("family", user, chat, style) do
    admin =
      Repo.one(
        from m in FamilyMember,
          where:
            m.user_id == ^user.id and m.family_id == ^chat.family_id and
              m.role == :admin,
          lock: "FOR SHARE"
      )

    if admin, do: put_style(Family, chat.family_id, :settings, style)
  end

  defp change("group", user, chat, style) do
    case Membership.as_admin(user.id, chat.id, fn group ->
           # Recheck after acquiring the row lock in case a close raced us.
           case lock_row(Conversation, group.id) do
             %{closed_at: nil} = row ->
               {:ok, update_style(row, :metadata, style)}

             _ ->
               {:error, :closed}
           end
         end) do
      {:ok, :ok} -> :ok
      error -> error
    end
  end

  defp change(_, _, _, _), do: {:error, :forbidden}

  defp lock_row(schema, id) do
    Repo.one!(from row in schema, where: row.id == ^id, lock: "FOR UPDATE")
  end

  defp put_style(schema, id, key, style) do
    schema |> lock_row(id) |> update_style(key, style)
  end

  defp update_style(row, key, style) do
    old = Map.get(row, key) || %{}

    settings =
      if style == "",
        do: Map.delete(old, "appearance"),
        else: Map.put(old, "appearance", style)

    row |> Ecto.Changeset.change(%{key => settings}) |> Repo.update!()
    :ok
  end
end
