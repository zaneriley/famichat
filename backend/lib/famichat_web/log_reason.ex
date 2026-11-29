defmodule FamichatWeb.LogReason do
  @moduledoc """
  Turns an error reason into a short tag that is safe to write to a log.

  An error reason can hold user data: a changeset holds the submitted
  params, and a tuple or struct can hold tokens or message text. Do not
  write `inspect(reason)` in a log message. Use `tag/1`, which gives only
  the kind of the error.
  """

  @spec tag(term()) :: String.t()
  def tag(reason) when is_atom(reason), do: Atom.to_string(reason)

  def tag(%Ecto.Changeset{} = changeset) do
    fields =
      changeset.errors
      |> Keyword.keys()
      |> Enum.uniq()
      |> Enum.map_join(",", &Atom.to_string/1)

    "invalid_changeset(#{fields})"
  end

  def tag(%{__exception__: true, __struct__: module}), do: inspect(module)
  def tag(%{__struct__: module}), do: inspect(module)

  def tag(reason) when is_tuple(reason) and tuple_size(reason) > 0 do
    case elem(reason, 0) do
      first when is_atom(first) -> "#{first}/#{tuple_size(reason)}"
      _ -> "tuple/#{tuple_size(reason)}"
    end
  end

  def tag(reason) when is_binary(reason), do: "binary"
  def tag(reason) when is_map(reason), do: "map"
  def tag(reason) when is_list(reason), do: "list"
  def tag(_reason), do: "term"
end
