defmodule Famichat.Auth.Sessions.RefreshRotation do
  @moduledoc false

  # A refresh token is checked against the session on the device.
  #
  #   * The current token: new tokens are issued.
  #   * The token before the current one (a reuse): the session ends. The
  #     device stays. A copied token is a reason to sign in again, not a
  #     reason to remove the device from its MLS groups, which destroys its
  #     keys.
  #   * Any other value: nothing changes. The caller has shown no secret of
  #     this session, and device ids are not secret (they are in rosters),
  #     so such a request must not be able to sign a device out or revoke
  #     it.
  #
  # Only "remove this device" revokes a device (ADR 013).

  alias Famichat.Accounts.UserDevice
  alias Famichat.Auth.Tokens.Storage
  alias Famichat.Auth.Sessions.DeviceStore
  alias Famichat.Repo

  @spec verify_and_rotate(
          UserDevice.t(),
          String.t(),
          (Famichat.Accounts.User.t(), UserDevice.t() ->
             {:ok, map(), Ecto.UUID.t(), UserDevice.t()})
        ) ::
          {:ok, map(), Ecto.UUID.t(), UserDevice.t()}
          | {:reuse_detected, Ecto.UUID.t()}
          | {:error, term()}
  def verify_and_rotate(%UserDevice{} = device, raw_refresh, issue_fun)
      when is_function(issue_fun, 2) do
    Repo.transaction(fn ->
      device_with_user = Repo.preload(device, :user)
      hash = Storage.hash(raw_refresh)

      cond do
        secure_compare(device_with_user.refresh_token_hash, hash) ->
          issue_fun.(device_with_user.user, device_with_user)

        secure_compare(device_with_user.previous_token_hash, hash) ->
          {:ok, _} = DeviceStore.end_session(device_with_user)

          telemetry(:end, %{
            user_id: device_with_user.user_id,
            device_id: device_with_user.device_id
          })

          {:reuse_detected, device_with_user.user_id}

        true ->
          {:invalid, device_with_user.user_id}
      end
    end)
    |> handle_transaction_result()
  end

  defp handle_transaction_result({:ok, {:ok, tokens, user_id, updated_device}}),
    do: {:ok, tokens, user_id, updated_device}

  defp handle_transaction_result({:ok, {:reuse_detected, user_id}}),
    do: {:reuse_detected, user_id}

  defp handle_transaction_result({:ok, {:invalid, _user_id}}),
    do: {:error, :invalid}

  defp handle_transaction_result({:error, reason}),
    do: {:error, reason}

  defp secure_compare(a, b) when is_binary(a) and is_binary(b),
    do: Plug.Crypto.secure_compare(a, b)

  defp secure_compare(_, _), do: false

  defp telemetry(action, metadata),
    do:
      :telemetry.execute(
        [:famichat, :auth, :sessions, action],
        %{count: 1},
        metadata
      )
end
