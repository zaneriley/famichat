defmodule Famichat.Chat.DeviceApproval do
  @moduledoc """
  Verify the proof carried by the new device on its first upload (DEV-07).
  The browser repeats this check against its own trusted signer. The server
  check keeps unapproved devices out of the ordinary enrollment flow.
  """
  alias Famichat.Accounts.UserDevice

  @spec check(UserDevice.t(), binary(), [UserDevice.t()], term()) ::
          {:ok, map() | nil} | {:error, :approval_required | :invalid_approval}
  def check(_device, _key, [], nil), do: {:ok, nil}
  def check(_device, _key, _others, nil), do: {:error, :approval_required}

  def check(device, key, others, %{"by" => by, "signature" => encoded})
      when is_binary(encoded) and byte_size(encoded) == 88 do
    with %UserDevice{mls_signature_key: signer} <-
           Enum.find(others, &(&1.device_id == by)),
         {:ok, <<signature::binary-size(64)>>} <- Base.decode64(encoded),
         {:ok, statement} <- statement(device, by, signer, key),
         true <- valid?(statement, signature, signer) do
      {:ok, %{"by" => by, "signature" => encoded}}
    else
      _ -> {:error, :invalid_approval}
    end
  end

  def check(_, _, _, _), do: {:error, :invalid_approval}

  defp statement(device, by, signer, key) do
    with {:ok, user} <- Ecto.UUID.dump(device.user_id),
         {:ok, source} <- Ecto.UUID.dump(by),
         {:ok, target} <- Ecto.UUID.dump(device.device_id) do
      {:ok,
       <<"Famichat device approval v1", 0, user::binary, source::binary,
         signer::binary, target::binary, key::binary>>}
    end
  end

  defp valid?(statement, signature, signer) do
    :crypto.verify(:eddsa, :none, statement, signature, [signer, :ed25519])
  end
end
