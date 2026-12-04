defmodule Famichat.Accounts.Types.EncryptedBinary do
  @moduledoc """
  Ecto type that stores a binary field (for example, a user's email address)
  encrypted with `Famichat.Vault`.

  Loading a stored value that fails authentication is an error, so a changed
  database value can never load as a real field value.
  """

  use Ecto.Type

  alias Famichat.Vault

  @impl Ecto.Type
  def type, do: :binary

  @impl Ecto.Type
  def cast(nil), do: {:ok, nil}
  def cast(value) when is_binary(value), do: {:ok, value}
  def cast(_value), do: :error

  @impl Ecto.Type
  def dump(nil), do: {:ok, nil}
  def dump(value) when is_binary(value), do: Vault.encrypt(value)
  def dump(_value), do: :error

  @impl Ecto.Type
  def load(nil), do: {:ok, nil}

  def load(ciphertext) when is_binary(ciphertext) do
    case Vault.decrypt(ciphertext) do
      {:ok, plaintext} -> {:ok, plaintext}
      {:error, :invalid_ciphertext} -> :error
    end
  end

  def load(_value), do: :error

  @impl Ecto.Type
  def embed_as(_format), do: :self
end
