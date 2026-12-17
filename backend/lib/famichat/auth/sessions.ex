defmodule Famichat.Auth.Sessions do
  @moduledoc """
  Device session management (access/refresh tokens, trust windows, revocation).
  """

  use Boundary,
    top_level?: true,
    exports: [],
    deps: [
      Famichat,
      Famichat.Accounts,
      Famichat.Auth.FamilyMembers,
      Famichat.Auth.RateLimit,
      Famichat.Auth.Runtime,
      Famichat.Auth.Tokens
    ]

  import Ecto.Query
  require Logger
  alias Famichat.Accounts.{FamilyMember, User, UserDevice}
  alias Famichat.Auth.FamilyMembers
  alias Famichat.Auth.RateLimit
  alias Famichat.Auth.Sessions.DeviceStore
  alias Famichat.Auth.Sessions.RefreshRotation
  alias Famichat.Auth.Sessions.SessionBinding
  alias Famichat.Auth.Tokens
  alias Famichat.Auth.Tokens.IssuedToken
  alias Famichat.Auth.Tokens.Policy
  alias Famichat.Repo

  @access_kind :access
  @refresh_kind :session_refresh
  @channel_bootstrap_kind :channel_bootstrap
  @refresh_ttl Policy.default_ttl(@refresh_kind)

  @doc """
  Starts a session on the device named by `device_info.id`.

  The caller chooses the device id, so this is for server-side callers only
  (seed tasks, QA tools, tests). QR sign-in reserves a fresh id server-side
  before key generation. Other browser sign-ins go through
  `start_session_for_browser/4`, which never takes a device id from the
  client.

  Starting a session on a device ends any earlier session on it: the earlier
  access and refresh tokens stop working. A revoked device cannot start a
  session (`{:error, :device_revoked}`), and a device id that belongs to
  another user is refused (`{:error, :device_owner_mismatch}`).
  """
  @spec start_session(User.t(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def start_session(%User{} = user, device_info, opts \\ []) do
    do_start_session(user, device_info, opts)
  end

  defp do_start_session(%User{} = user, device_info, opts)
       when is_map(device_info) do
    with :ok <- assert_user_sessionable(user) do
      want_remember? =
        Keyword.get(
          opts,
          :remember_device?,
          Keyword.get(opts, :remember, false)
        )

      can_remember? = policy_allows_remembering?(user)
      should_remember? = want_remember? and can_remember?

      if want_remember? and not can_remember? do
        Logger.info(
          "[Sessions] Device remember requested but denied by user policy",
          user_id: user.id
        )
      end

      Repo.transact(fn ->
        open_session(user, device_info, should_remember?)
      end)
    end
  end

  defp do_start_session(user, device_info, opts) do
    do_start_session(user, Map.new(device_info), opts)
  end

  @doc """
  Starts a session for a sign-in from a browser.

  `remembered_device_id` is the device id this browser holds for this user
  (from the signed device cookie), or `nil`. It is reused when that device
  exists, belongs to `user`, and is not revoked. In every other case a new
  device id is minted. A revoked device id is never reused. Any `:id` in
  `device_info` is ignored.
  """
  @spec start_session_for_browser(User.t(), String.t() | nil, map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def start_session_for_browser(
        %User{} = user,
        remembered_device_id,
        device_info,
        opts \\ []
      )
      when is_map(device_info) do
    device_info = Map.drop(device_info, [:id, "id"])

    device_id =
      if reusable_device?(user.id, remembered_device_id) do
        remembered_device_id
      else
        Ecto.UUID.generate()
      end

    case start_session(user, Map.put(device_info, :id, device_id), opts) do
      # The device was revoked between the check and the write.
      {:error, :device_revoked} ->
        start_session(
          user,
          Map.put(device_info, :id, Ecto.UUID.generate()),
          opts
        )

      result ->
        result
    end
  end

  defp reusable_device?(user_id, device_id) when is_binary(device_id) do
    case DeviceStore.fetch(device_id) do
      {:ok, %UserDevice{user_id: ^user_id, revoked_at: nil}} -> true
      _ -> false
    end
  end

  defp reusable_device?(_user_id, _device_id), do: false

  @doc """
  Ends the session on a device and keeps the device.

  The access token, the refresh token and any channel token of the session
  stop working. The device row stays active, so the next sign-in from the
  same browser gets the same device id. Use `revoke_device/2` to remove a
  device.
  """
  @spec end_session(Ecto.UUID.t(), String.t()) ::
          {:ok, :ended} | {:error, :not_found}
  def end_session(user_id, device_id)
      when is_binary(user_id) and is_binary(device_id) do
    case DeviceStore.fetch(device_id) do
      {:ok, %UserDevice{user_id: ^user_id} = device} ->
        do_end_session(device)

      _ ->
        {:error, :not_found}
    end
  end

  def end_session(_user_id, _device_id), do: {:error, :not_found}

  @doc """
  Ends this login even if a concurrent renewal just replaced its cookie.
  Starting another login clears both hashes. This lets a sign-out work after the access token
  has expired. A token that does not match changes nothing.
  """
  @spec end_session_with_refresh_token(String.t(), String.t()) ::
          {:ok, :ended} | {:error, :not_found}
  def end_session_with_refresh_token(device_id, raw_refresh)
      when is_binary(device_id) and is_binary(raw_refresh) do
    case DeviceStore.with_lock(
           device_id,
           &end_matching_session(&1, raw_refresh)
         ) do
      {:error, :device_not_found} -> {:error, :not_found}
      result -> result
    end
  end

  def end_session_with_refresh_token(_device_id, _raw_refresh),
    do: {:error, :not_found}

  defp end_matching_session(device, raw) do
    case RefreshRotation.match_token(device, raw) do
      :invalid -> {:error, :not_found}
      _ -> do_end_session(device)
    end
  end

  defp do_end_session(%UserDevice{} = device) do
    {:ok, _device} = DeviceStore.end_session(device)
    telemetry(:end, %{user_id: device.user_id, device_id: device.device_id})
    {:ok, :ended}
  end

  defp open_session(user, device_info, should_remember?) do
    with {:ok, normalized} <- DeviceStore.normalize_info(device_info),
         {:ok, device} <-
           DeviceStore.upsert(user, normalized, should_remember?, @refresh_ttl),
         {:ok, tokens, _user_id, updated_device} <-
           issue_session_tokens(user, device) do
      telemetry(:start, %{
        user_id: user.id,
        device_id: updated_device.device_id,
        remembered: should_remember?
      })

      {:ok, tokens}
    end
  end

  # Reject users that are not yet fully active. Pending users have no passkey
  # yet and must complete the registration ceremony before getting a session.
  # Locked and deleted users must not be able to start sessions.
  defp assert_user_sessionable(%User{status: status})
       when status in [:locked, :deleted, :pending] do
    {:error, :user_not_active}
  end

  defp assert_user_sessionable(%User{}), do: :ok

  @spec refresh_session(String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def refresh_session(device_id, raw_refresh) do
    result =
      with :ok <- rate_limit_refresh(device_id) do
        DeviceStore.with_lock(device_id, &rotate(&1, raw_refresh))
      end

    handle_rotation_result(device_id, result)
  end

  defp rotate(device, raw) do
    with :ok <- renewable(device) do
      RefreshRotation.verify_and_rotate(device, raw, &issue_session_tokens/2)
    end
  end

  @doc "Resolve a browser cookie without rotating it or trusting a client-supplied identity."
  @spec browser_device(binary() | nil, binary() | nil, binary() | nil) ::
          {:ok, UserDevice.t()} | :signed_out
  def browser_device(access, id, refresh) when is_binary(id) do
    with {:ok, device} <- DeviceStore.fetch(id),
         true <- valid_browser?(device, access, refresh) do
      {:ok, device}
    else
      _ -> :signed_out
    end
  end

  def browser_device(_, _, _), do: :signed_out

  defp valid_browser?(device, access, refresh) do
    id = device.device_id

    match?({:ok, %{device_id: ^id}}, verify_access_token(access)) or
      (is_binary(refresh) and renewable(device) == :ok and
         RefreshRotation.match_token(device, refresh) == :current)
  end

  # An interrupted HTTP response may have spent the cookie already. Check
  # without presenting it for a second rotation. This never grants access.
  @spec can_resume?(String.t() | nil, String.t() | nil) :: boolean()
  def can_resume?(device_id, raw)
      when is_binary(device_id) and is_binary(raw) do
    with {:ok, device} <- DeviceStore.fetch(device_id),
         :ok <- renewable(device) do
      RefreshRotation.match_token(device, raw) == :current
    else
      _ -> false
    end
  end

  def can_resume?(_, _), do: false

  defp renewable(device) do
    with :ok <- ensure_not_revoked(device),
         :ok <- ensure_session_active(device) do
      ensure_trust_active(device, [])
    end
  end

  defp handle_rotation_result(device_id, {:ok, tokens, user_id, _new_device}) do
    telemetry(:refresh, %{user_id: user_id, device_id: device_id})
    emit_refresh_metric(:success, %{user_id: user_id, device_id: device_id})
    {:ok, tokens}
  end

  defp handle_rotation_result(device_id, {:reuse_detected, user_id}) do
    telemetry(:refresh_reuse_detected, %{user_id: user_id, device_id: device_id})

    emit_refresh_metric(:reuse_detected, %{
      user_id: user_id,
      device_id: device_id
    })

    {:error, :reuse_detected}
  end

  defp handle_rotation_result(device_id, {:error, reason}) do
    emit_refresh_metric(:invalid, %{device_id: device_id, reason: reason})
    {:error, reason}
  end

  @spec revoke_device(Ecto.UUID.t(), String.t()) ::
          {:ok, :revoked} | {:error, :not_found}
  def revoke_device(user_id, device_id) do
    case Repo.get_by(UserDevice, user_id: user_id, device_id: device_id) do
      %UserDevice{} = device ->
        {:ok, _} =
          device
          |> UserDevice.changeset(%{revoked_at: DateTime.utc_now()})
          |> Repo.update()

        telemetry(:revoke, %{user_id: user_id, device_id: device_id})
        {:ok, :revoked}

      nil ->
        {:error, :not_found}
    end
  end

  @spec verify_access_token(String.t() | nil) ::
          {:ok, %{user_id: Ecto.UUID.t(), device_id: String.t()}}
          | {:error, term()}
  def verify_access_token(nil), do: {:error, :no_token}

  def verify_access_token(token) when is_binary(token) do
    with {:ok, payload} <- Tokens.verify(@access_kind, token),
         {:ok, device} <- DeviceStore.fetch(payload["device_id"]),
         :ok <- ensure_device_matches(device, payload["user_id"]),
         :ok <- ensure_session_bound(device, payload["sid"]),
         :ok <- ensure_trust_active(device, allow_nil: true) do
      {:ok, %{user_id: device.user_id, device_id: device.device_id}}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Issues a short-lived channel bootstrap token scoped to the given device
  and live socket ID. The token is for one-time use on WS connect only
  and is delivered over the already-authenticated LiveView WebSocket,
  never placed in the DOM.
  """
  @spec issue_channel_token(Ecto.UUID.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def issue_channel_token(user_id, device_id, socket_id)
      when is_binary(user_id) and is_binary(device_id) and is_binary(socket_id) do
    issue_for_session(@channel_bootstrap_kind, user_id, device_id, %{
      "socket_id" => socket_id
    })
  end

  @doc """
  Issues an access token for the device of a signed-in page, bound to its
  session like the token of a sign-in. The client core in the page uses it
  for the device API (the same API as a native device). The page keeps it in
  memory only and asks again when it expires.
  """
  @spec issue_access_token(Ecto.UUID.t(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def issue_access_token(user_id, device_id)
      when is_binary(user_id) and is_binary(device_id) do
    issue_for_session(@access_kind, user_id, device_id, %{})
  end

  defp issue_for_session(kind, user_id, device_id, extra) do
    with :ok <- device_access_state(user_id, device_id),
         {:ok, %UserDevice{refresh_token_hash: session_hash}} <-
           DeviceStore.fetch(device_id),
         :ok <- ensure_session_active(session_hash) do
      payload =
        Map.merge(extra, %{
          "user_id" => user_id,
          "device_id" => device_id,
          "sid" => SessionBinding.from_refresh_hash(session_hash)
        })

      case Tokens.issue(kind, payload) do
        {:ok, %IssuedToken{raw: raw}} -> {:ok, raw}
        error -> error
      end
    end
  end

  @doc """
  Verifies a channel bootstrap token. Returns the user_id and device_id
  on success. The caller (UserSocket) is responsible for final device
  state checks after verification.
  """
  @spec verify_channel_token(String.t()) ::
          {:ok, %{user_id: Ecto.UUID.t(), device_id: String.t()}}
          | {:error, term()}
  def verify_channel_token(token) when is_binary(token) do
    with {:ok, payload} <- Tokens.verify(@channel_bootstrap_kind, token),
         {:ok, device} <- DeviceStore.fetch(payload["device_id"]),
         :ok <- ensure_device_matches(device, payload["user_id"]),
         :ok <- ensure_session_bound(device, payload["sid"]),
         :ok <- ensure_trust_active(device, allow_nil: true) do
      {:ok, %{user_id: device.user_id, device_id: device.device_id}}
    end
  end

  @spec device_access_state(Ecto.UUID.t(), String.t()) ::
          :ok
          | {:error,
             :invalid
             | :device_not_found
             | :revoked
             | :trust_required
             | :trust_expired}
  def device_access_state(user_id, device_id)
      when is_binary(user_id) and is_binary(device_id) do
    with {:ok, device} <- DeviceStore.fetch(device_id),
         :ok <- check_device_access(device, user_id) do
      :ok
    else
      {:error, :device_not_found} ->
        {:error, :device_not_found}

      {:error, :revoked} ->
        {:error, :revoked}

      {:error, :trust_required} ->
        {:error, :trust_required}

      {:error, :trust_expired} ->
        {:error, :trust_expired}

      {:error, _reason} ->
        {:error, :invalid}
    end
  end

  def device_access_state(_user_id, _device_id), do: {:error, :invalid}

  @spec device_active?(Ecto.UUID.t(), String.t()) :: boolean()
  def device_active?(user_id, device_id)
      when is_binary(user_id) and is_binary(device_id) do
    device_access_state(user_id, device_id) == :ok
  end

  @doc "Hold the device against revocation until the caller commits its decision."
  @spec lock_active_device?(Ecto.UUID.t(), String.t()) :: boolean()
  def lock_active_device?(user_id, device_id) do
    true = Repo.in_transaction?()

    query =
      from d in UserDevice,
        where: d.device_id == ^device_id and d.user_id == ^user_id,
        lock: "FOR SHARE"

    case Repo.one(query) do
      nil -> false
      device -> check_device_access(device, user_id) == :ok
    end
  end

  @spec require_reauth?(Ecto.UUID.t(), String.t(), atom()) :: boolean()
  def require_reauth?(user_id, device_id, _action) do
    with {:ok, device} <- DeviceStore.fetch(device_id),
         true <- device.user_id == user_id,
         false <- is_nil(device.trusted_until) do
      DateTime.compare(device.trusted_until, DateTime.utc_now()) == :lt
    else
      _ -> true
    end
  end

  ## Helpers

  defp check_device_access(device, user_id) do
    with :ok <- ensure_device_owner(device, user_id),
         :ok <- ensure_not_revoked(device),
         :ok <- ensure_session_active(device) do
      ensure_trust_active(device, allow_nil: true)
    end
  end

  defp issue_session_tokens(%User{} = user, %UserDevice{} = device) do
    now = DateTime.utc_now()
    trusted_until = device.trusted_until

    {:ok, %IssuedToken{raw: refresh_raw, hash: refresh_hash}} =
      Tokens.issue(@refresh_kind, %{"device_id" => device.device_id})

    {:ok, device} =
      device
      |> UserDevice.changeset(%{
        refresh_token_hash: refresh_hash,
        previous_token_hash: device.refresh_token_hash,
        trusted_until: trusted_until,
        last_active_at: now
      })
      |> Repo.update()

    # "sid" binds the access token to this session of the device. Ending the
    # session clears the refresh hash, so the token stops verifying even
    # though the device row stays active.
    access_payload = %{
      "user_id" => user.id,
      "device_id" => device.device_id,
      "sid" => SessionBinding.from_refresh_hash(refresh_hash)
    }

    {:ok, %IssuedToken{raw: access}} =
      Tokens.issue(@access_kind, access_payload, access_clock())

    {:ok,
     %{
       user_id: user.id,
       access_token: access,
       refresh_token: refresh_raw,
       device_id: device.device_id,
       trusted_until: trusted_until
     }, user.id, device}
  end

  # The browser restart fixture can issue a nearly expired token.
  # Only test builds have a configurable clock. Validation always uses real time.
  if Application.compile_env(:famichat, :environment) == :test do
    defp access_clock do
      case Application.get_env(:famichat, :test_access_age) do
        nil -> []
        age -> [signed_at: System.system_time(:second) - age]
      end
    end
  else
    defp access_clock, do: []
  end

  defp ensure_not_revoked(%UserDevice{revoked_at: nil}), do: :ok
  defp ensure_not_revoked(_), do: {:error, :revoked}

  # A device with no refresh hash has no session: the person signed out, or
  # no session was ever started on it.
  defp ensure_session_active(%UserDevice{refresh_token_hash: hash}),
    do: ensure_session_active(hash)

  defp ensure_session_active(hash) when is_binary(hash), do: :ok
  defp ensure_session_active(_), do: {:error, :session_ended}

  # A token is bound to the session that issued it. The previous refresh
  # hash is accepted too, so an access token survives one refresh rotation
  # until its own short lifetime ends.
  defp ensure_session_bound(%UserDevice{} = device, sid) when is_binary(sid) do
    bound? =
      Enum.any?(
        [device.refresh_token_hash, device.previous_token_hash],
        &SessionBinding.matches?(&1, sid)
      )

    if bound?, do: :ok, else: {:error, :invalid}
  end

  defp ensure_session_bound(_device, _sid), do: {:error, :invalid}

  defp ensure_trust_active(%UserDevice{trusted_until: nil}, opts) do
    if Keyword.get(opts, :allow_nil, false) do
      :ok
    else
      {:error, :trust_required}
    end
  end

  defp ensure_trust_active(%UserDevice{trusted_until: trusted_until}, _opts) do
    if DateTime.compare(trusted_until, DateTime.utc_now()) != :gt do
      {:error, :trust_expired}
    else
      :ok
    end
  end

  defp policy_allows_remembering?(%User{enrollment_required_since: nil}),
    do: true

  defp policy_allows_remembering?(%User{}), do: false

  defp ensure_device_matches(
         %UserDevice{user_id: user_id, revoked_at: nil},
         user_id
       ),
       do: :ok

  defp ensure_device_matches(_, _), do: {:error, :invalid}

  defp ensure_device_owner(%UserDevice{user_id: user_id}, user_id), do: :ok
  defp ensure_device_owner(_device, _user_id), do: {:error, :invalid}

  defp rate_limit_refresh(device_id) do
    case RateLimit.check(
           :"session.refresh",
           device_id,
           limit: 6,
           interval: 60 * 60
         ) do
      :ok -> :ok
      {:error, {:rate_limited, _}} = error -> error
    end
  end

  defp telemetry(action, metadata) do
    :telemetry.execute(
      [:famichat, :auth, :sessions, action],
      %{count: 1},
      metadata
    )
  end

  defp emit_refresh_metric(action, metadata) do
    :telemetry.execute(
      [:famichat, :auth, :sessions, :refresh],
      %{count: 1},
      Map.put(metadata, :result, action)
    )
  end

  @spec revoke_all_for_user(Ecto.UUID.t()) :: :ok
  def revoke_all_for_user(user_id) do
    from(d in UserDevice,
      where: d.user_id == ^user_id and is_nil(d.revoked_at)
    )
    |> Repo.all()
    |> Enum.each(fn device ->
      case DeviceStore.revoke(device) do
        {:ok, _} ->
          telemetry(:revoke, %{user_id: user_id, device_id: device.device_id})

        {:error, _changeset} ->
          :ok
      end
    end)

    :ok
  end

  @spec revoke_all_for_family(Ecto.UUID.t(), Ecto.UUID.t()) ::
          :ok | {:error, :forbidden | :not_in_family}
  def revoke_all_for_family(admin_id, family_id) do
    with {:ok, _membership} <-
           FamilyMembers.ensure_admin_membership(admin_id, family_id) do
      member_ids =
        from(m in FamilyMember,
          where: m.family_id == ^family_id,
          select: m.user_id
        )
        |> Repo.all()

      Enum.each(member_ids, &revoke_all_for_user/1)
      :ok
    end
  end
end
