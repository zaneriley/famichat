defmodule Famichat.Vault do
  @moduledoc """
  Field-level encryption at rest (for example, the invite token kept in a
  pairing token's payload).

  AES-256-GCM over Erlang's `:crypto`. Each call uses a fresh random IV, so the
  same plaintext never gives the same ciphertext twice.

  The byte format is the one the cloak library (1.1.4) wrote for its
  `Cloak.Ciphers.AES.GCM` cipher, so values stored before cloak was removed
  still decrypt:

      <<1, byte_size(tag), tag::binary, iv::16 bytes, auth_tag::16 bytes, ciphertext::binary>>

  with tag `"AES.GCM.V1"` and additional data `"AES256GCM"`.

  Decryption fails closed: a value that is changed, truncated, under another
  tag, or under another key gives `{:error, :invalid_ciphertext}` (and
  `decrypt!/1` raises). It never returns a value it could not authenticate.

  The key comes from `config :famichat, Famichat.Vault, key: <32 bytes>`, set
  from `FAMICHAT_VAULT_KEY` in `config/runtime.exs`.
  """

  @cipher :aes_256_gcm
  @tag "AES.GCM.V1"
  @header <<1, byte_size(@tag)>> <> @tag
  @aad "AES256GCM"
  @iv_bytes 16
  @auth_tag_bytes 16
  @key_bytes 32

  defmodule DecryptError do
    @moduledoc "Raised by `Famichat.Vault.decrypt!/1` for a value it cannot authenticate."
    defexception message:
                   "ciphertext failed authentication or has the wrong format"
  end

  @doc "Encrypts `plaintext`. Returns `{:ok, ciphertext}`."
  @spec encrypt(binary()) :: {:ok, binary()}
  def encrypt(plaintext) when is_binary(plaintext) do
    iv = :crypto.strong_rand_bytes(@iv_bytes)

    {ciphertext, auth_tag} =
      :crypto.crypto_one_time_aead(
        @cipher,
        key(),
        iv,
        plaintext,
        @aad,
        @auth_tag_bytes,
        true
      )

    {:ok, @header <> iv <> auth_tag <> ciphertext}
  end

  @doc "Encrypts `plaintext` and returns the ciphertext."
  @spec encrypt!(binary()) :: binary()
  def encrypt!(plaintext) do
    {:ok, ciphertext} = encrypt(plaintext)
    ciphertext
  end

  @doc """
  Decrypts and authenticates `ciphertext`.

  Returns `{:ok, plaintext}`, or `{:error, :invalid_ciphertext}` when the value
  has the wrong format or fails the GCM authentication check.
  """
  @spec decrypt(binary()) :: {:ok, binary()} | {:error, :invalid_ciphertext}
  def decrypt(
        <<@header, iv::binary-size(@iv_bytes),
          auth_tag::binary-size(@auth_tag_bytes), ciphertext::binary>>
      ) do
    case :crypto.crypto_one_time_aead(
           @cipher,
           key(),
           iv,
           ciphertext,
           @aad,
           auth_tag,
           false
         ) do
      plaintext when is_binary(plaintext) -> {:ok, plaintext}
      :error -> {:error, :invalid_ciphertext}
    end
  end

  def decrypt(_other), do: {:error, :invalid_ciphertext}

  @doc "Decrypts `ciphertext`. Raises `Famichat.Vault.DecryptError` when it cannot."
  @spec decrypt!(binary()) :: binary()
  def decrypt!(ciphertext) do
    case decrypt(ciphertext) do
      {:ok, plaintext} -> plaintext
      {:error, :invalid_ciphertext} -> raise DecryptError
    end
  end

  defp key do
    config = Application.fetch_env!(:famichat, __MODULE__)

    case Keyword.fetch!(config, :key) do
      key when is_binary(key) and byte_size(key) == @key_bytes ->
        key

      _other ->
        raise ArgumentError,
              "Famichat.Vault key must be exactly #{@key_bytes} bytes"
    end
  end
end
