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

  @spec match_token(UserDevice.t(), String.t()) ::
          :current | :previous | :invalid
  def match_token(device, raw) do
    hash = Storage.hash(raw)

    cond do
      secure_compare(device.refresh_token_hash, hash) -> :current
      secure_compare(device.previous_token_hash, hash) -> :previous
      true -> :invalid
    end
  end

  # The device row is already locked. A reuse ends the session in the
  # same transaction. Its result must commit even though the client fails.
  @spec verify_and_rotate(UserDevice.t(), String.t(), function()) :: tuple()
  def verify_and_rotate(device, raw, issue) do
    true = Repo.in_transaction?()

    case match_token(device, raw) do
      :current ->
        issue.(Repo.preload(device, :user).user, device)

      :previous ->
        {:ok, _} = DeviceStore.end_session(device)
        telemetry(:end, %{user_id: device.user_id, device_id: device.device_id})
        {:reuse_detected, device.user_id}

      :invalid ->
        {:error, :invalid}
    end
  end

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
