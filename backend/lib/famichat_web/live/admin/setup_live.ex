defmodule FamichatWeb.AdminLive.SetupLive do
  @moduledoc """
  LiveView for the first-run admin bootstrap flow.

  This is the primary entry point for setting up a fresh Famichat instance.
  No authentication is required — this IS the authentication bootstrap path.

  ## Steps

    1. `:check` (on mount): Checks whether any users exist. If count > 0,
       jumps to `:already_bootstrapped`. Otherwise proceeds to `:bootstrap`.

    2. `:bootstrap`: Form collecting `username` and optional `family_name`.
       On submit calls `Onboarding.bootstrap_admin/2`. On success, assigns
       the passkey_register_token and advances to `:register_passkey`.

    3. `:register_passkey`: Shows a button wired to the `PasskeyAdminSetup`
       JS hook. The hook drives the WebAuthn ceremony, then pushes
       `"register-success"` or `"register-error"` back here.

    4. `:issue_invite`: Shows a "Generate invite link" button. On click calls
       `Onboarding.issue_invite/3`. On success assigns the invite URL and
       advances to `:show_invite`.

    5. `:show_invite`: Displays the full invite URL and options to generate
       another or proceed to login.

    6. `:already_bootstrapped`: Shown when admin already exists.

    7. `:setup_in_progress`: Shown to a browser that did not start a
       bootstrap whose passkey step is still open.

  ## Who may resume

  Steps 3 and 4 are resumed (after a reload or reconnect) only for the browser
  that ran step 2, matched by `FamichatWeb.Plugs.EnrollmentBinding`, or, for
  step 4, a browser signed in as the admin. Everyone else gets step 6 or 7.
  """

  use FamichatWeb, :live_view

  require Logger

  @recoverable_codes ~w(cancelled aborted network passkey_registration_failed
                        challenge_failed invalid_challenge expired used)

  alias Famichat.Accounts.FirstRun
  alias Famichat.Auth.Onboarding
  alias Famichat.Auth.Passkeys
  alias Famichat.Auth.Identity
  alias Famichat.Auth.Sessions
  alias FamichatWeb.Plugs.EnrollmentBinding

  @impl true
  def mount(_params, session, socket) do
    socket =
      socket
      |> assign(:enrollment_binding, EnrollmentBinding.from_session(session))
      |> assign(:signed_in_user_id, signed_in_user_id(session))

    cond do
      connected?(socket) ->
        mount_connected(socket)

      FirstRun.bootstrapped?() and not incomplete_bootstrap_available?() ->
        {:ok,
         socket
         |> setup_socket(:already_bootstrapped)
         |> redirect(to: locale_path(socket, "/login"))}

      true ->
        {:ok, setup_socket(socket, :check)}
    end
  end

  defp mount_connected(socket) do
    # fetch_incomplete_bootstrap/0 handles count == 0 internally — it guards
    # with `with 1 <- count` and returns {:error, :not_found} for zero users.
    # fetch_admin_awaiting_first_invite/0 does the same. So we avoid an upfront
    # count query and only fall back to a count in the rare fully-bootstrapped
    # branch (count > 1 case).
    case Onboarding.fetch_incomplete_bootstrap() do
      {:ok, user, family} ->
        # User created but passkey not yet registered. Only the browser that
        # created the admin may retry the ceremony. Anyone else sees a
        # static page and never gets a passkey registration token. (Not a
        # redirect to /login: LocaleRedirection sends /login back here
        # while bootstrap is incomplete.)
        if Onboarding.enrollment_bound?(user, socket.assigns.enrollment_binding) do
          resume_passkey_step(socket, user, family)
        else
          {:ok, setup_socket(socket, :setup_in_progress)}
        end

      {:error, :not_found} ->
        # The user has a passkey, so fetch_incomplete_bootstrap/0 saw
        # has_active_passkey? == true and returned :not_found. But if exactly
        # one community_admin user exists with a passkey and a family, they
        # are in the ":issue_invite" step — passkey just registered but first
        # invite not yet generated. Resume that step instead of booting them
        # to /login (which was the P0 reconnect-redirect bug).
        mount_awaiting_invite_or_fresh(socket)
    end
  rescue
    e in [Ecto.ConstraintError, DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.error(
        "[SetupLive] mount_connected crashed: #{Exception.message(e)}"
      )

      {:ok,
       socket
       |> assign(:step, :mount_error)
       |> assign(
         :error_message,
         gettext("Something went wrong loading this page.")
       )}
  end

  defp resume_passkey_step(socket, user, family) do
    case Onboarding.reissue_passkey_token(user.id) do
      {:ok, token} ->
        {:ok,
         socket
         |> setup_socket(:register_passkey)
         |> assign(:passkey_register_token, token)
         |> assign(:admin_user_id, user.id)
         |> assign(:family_id, family.id)
         |> assign(:username, user.username)}

      {:error, _reason} ->
        # :already_registered means the passkey exists after all, so
        # bootstrap is complete. Other errors also end at /login.
        {:ok, redirect_away(socket)}
    end
  end

  defp redirect_away(socket) do
    socket
    |> setup_socket(:already_bootstrapped)
    |> push_navigate(to: locale_path(socket, "/login"))
  end

  defp mount_awaiting_invite_or_fresh(socket) do
    case Onboarding.fetch_admin_awaiting_first_invite() do
      {:ok, user, family} ->
        if may_act_as_admin?(socket, user) do
          resume_issue_invite_step(socket, user, family)
        else
          # A stranger must not mint invites into the admin's family.
          {:ok, redirect_away(socket)}
        end

      {:error, :not_found} ->
        # Neither incomplete bootstrap nor awaiting invite. Determine whether
        # this is a fresh install (count == 0) or a fully-bootstrapped instance.
        mount_fresh_or_bootstrapped(socket)
    end
  end

  # The admin is the browser that ran bootstrap (same enrollment binding) or
  # a browser signed in as the admin.
  defp may_act_as_admin?(socket, user) do
    socket.assigns.signed_in_user_id == user.id or
      Onboarding.enrollment_bound?(user, socket.assigns.enrollment_binding)
  end

  defp signed_in_user_id(session) do
    case Sessions.verify_access_token(session["access_token"]) do
      {:ok, %{user_id: user_id}} -> user_id
      _ -> nil
    end
  end

  defp resume_issue_invite_step(socket, user, family) do
    {:ok,
     socket
     |> setup_socket(:issue_invite)
     |> assign(:admin_user_id, user.id)
     |> assign(:family_id, family.id)
     |> assign(:username, user.username)}
  end

  defp mount_fresh_or_bootstrapped(socket) do
    if Identity.count_users() == 0 do
      {:ok, setup_socket(socket, :bootstrap)}
    else
      {:ok,
       socket
       |> setup_socket(:already_bootstrapped)
       |> push_navigate(to: locale_path(socket, "/login"))}
    end
  end

  defp setup_socket(socket, step) do
    socket
    |> assign(:step, step)
    |> assign(:username, "")
    |> assign(:family_name, "")
    |> assign(:error, nil)
    |> assign(:passkey_register_token, nil)
    |> assign(:admin_user_id, nil)
    |> assign(:family_id, nil)
    |> assign(:invite_url, nil)
    |> assign(:copied, false)
    |> assign(:copy_failed, false)
    |> assign(:error_message, nil)
    |> assign_page_metadata(gettext("Set up your family space"))
  end

  @impl true
  def handle_event(
        "submit-bootstrap",
        %{"username" => username, "family_name" => family_name},
        socket
      ) do
    username = String.trim(username)
    family_name = String.trim(family_name)

    family_name_or_default =
      if family_name == "", do: "My Family", else: family_name

    case Onboarding.bootstrap_admin(username, %{
           "family_name" => family_name_or_default,
           enrollment_binding: socket.assigns.enrollment_binding
         }) do
      {:ok, %{user: user, family: family, passkey_register_token: token}} ->
        {:noreply,
         socket
         |> assign(:step, :register_passkey)
         |> assign(:passkey_register_token, token)
         |> assign(:admin_user_id, user.id)
         |> assign(:family_id, family.id)
         |> assign(:username, user.username)
         |> assign(:error, nil)}

      {:error, :admin_exists} ->
        {:noreply,
         socket
         |> assign(:step, :already_bootstrapped)
         |> assign(:error, nil)}

      {:error, :username_required} ->
        {:noreply, assign(socket, :error, :username_required)}

      {:error, :invalid_input} ->
        {:noreply, assign(socket, :error, :username_too_short)}

      {:error, :username_too_long} ->
        {:noreply, assign(socket, :error, :username_too_long)}

      {:error, reason} ->
        Logger.warning(
          "[SetupLive] bootstrap_admin unexpected error: #{inspect(reason)}"
        )

        {:noreply, assign(socket, :error, :unexpected)}
    end
  end

  @impl true
  def handle_event("register-success", _params, socket) do
    # The client sends this event, so check that the passkey really exists
    # before the invite step is shown.
    admin_user_id = socket.assigns.admin_user_id

    if is_binary(admin_user_id) and Passkeys.has_active_passkey?(admin_user_id) do
      {:noreply, assign(socket, :step, :issue_invite)}
    else
      {:noreply, assign(socket, :error, :unexpected)}
    end
  end

  # Recoverable errors — re-issue the passkey token so the button works on the
  # next attempt. If re-issuance reveals the passkey already exists, advance
  # straight to :issue_invite. If re-issuance fails for any other reason, fall
  # through to a fatal display.
  @impl true
  def handle_event(
        "register-error",
        %{"code" => code, "message" => message},
        socket
      )
      when code in @recoverable_codes do
    Logger.info("[SetupLive] Recoverable passkey error (#{code}): #{message}")

    case Onboarding.reissue_passkey_token(socket.assigns.admin_user_id) do
      {:ok, new_token} ->
        {:noreply,
         socket
         |> assign(:passkey_register_token, new_token)
         |> assign(:error, {:recoverable, message})}

      {:error, :already_registered} ->
        # The passkey actually enrolled even though the hook reported failure.
        {:noreply, assign(socket, :step, :issue_invite)}

      {:error, _reason} ->
        {:noreply, assign(socket, :error, {:fatal, message})}
    end
  end

  # already_registered — check the database before deciding.
  def handle_event("register-error", %{"code" => "already_registered"}, socket) do
    if Passkeys.has_active_passkey?(socket.assigns.admin_user_id) do
      {:noreply, assign(socket, :step, :issue_invite)}
    else
      {:noreply,
       assign(
         socket,
         :error,
         {:fatal, gettext("A passkey setup conflict occurred. Please reload.")}
       )}
    end
  end

  # Fatal errors — unsupported browser or other non-retriable condition.
  def handle_event(
        "register-error",
        %{"code" => _code, "message" => message},
        socket
      ) do
    Logger.warning("[SetupLive] Fatal passkey error: #{message}")
    {:noreply, assign(socket, :error, {:fatal, message})}
  end

  # Legacy / no-code fallback — treat as recoverable.
  def handle_event("register-error", %{"message" => message}, socket) do
    Logger.warning(
      "[SetupLive] Passkey registration error (no code): #{message}"
    )

    {:noreply, assign(socket, :error, {:recoverable, message})}
  end

  # Bare catch-all.
  def handle_event("register-error", _params, socket) do
    {:noreply, assign(socket, :error, {:recoverable, gettext("Unknown error")})}
  end

  @impl true
  def handle_event("generate_invite", _params, socket) do
    admin_user_id = socket.assigns.admin_user_id
    family_id = socket.assigns.family_id

    if is_nil(admin_user_id) or is_nil(family_id) do
      {:noreply, assign(socket, :error, :not_logged_in)}
    else
      case Onboarding.issue_invite(admin_user_id, nil, %{
             household_id: family_id,
             role: "member"
           }) do
        {:ok, %{invite: invite_token}} ->
          invite_url =
            "#{base_url()}#{locale_path(socket, "/invites/#{invite_token}")}"

          {:noreply,
           socket
           |> assign(:step, :show_invite)
           |> assign(:invite_url, invite_url)
           |> assign(:error, nil)}

        {:error, reason} ->
          Logger.warning("[SetupLive] issue_invite error: #{inspect(reason)}")
          {:noreply, assign(socket, :error, :invite_failed)}
      end
    end
  end

  @impl true
  def handle_event("generate_another", _params, socket) do
    {:noreply,
     socket
     |> assign(:step, :issue_invite)
     |> assign(:invite_url, nil)
     |> assign(:error, nil)}
  end

  @impl true
  def handle_event("reload_page", _params, socket) do
    {:noreply, push_navigate(socket, to: locale_path(socket, "/setup"))}
  end

  @impl true
  def handle_event("copied", _params, socket) do
    Process.send_after(self(), :reset_copied, 2000)
    {:noreply, socket |> assign(:copied, true) |> assign(:copy_failed, false)}
  end

  @impl true
  def handle_event("copy-failed", _params, socket) do
    Process.send_after(self(), :reset_copy_failed, 4000)
    {:noreply, assign(socket, :copy_failed, true)}
  end

  @impl true
  def handle_info(:reset_copied, socket) do
    {:noreply, assign(socket, :copied, false)}
  end

  @impl true
  def handle_info(:reset_copy_failed, socket) do
    {:noreply, assign(socket, :copy_failed, false)}
  end

  defp base_url do
    FamichatWeb.Endpoint.url()
  end

  defp incomplete_bootstrap_available? do
    match?({:ok, _, _}, Onboarding.fetch_incomplete_bootstrap()) or
      match?({:ok, _, _}, Onboarding.fetch_admin_awaiting_first_invite())
  end

  defp error_message(:username_required), do: gettext("Please enter your name.")

  defp error_message(:username_too_short),
    do: gettext("Your name needs to be at least 1 character.")

  defp error_message(:username_too_long),
    do: gettext("Your name must be 50 characters or fewer.")

  defp error_message(:unexpected),
    do: gettext("Something went wrong \u2014 please try again.")

  defp error_message(:invite_failed),
    do: gettext("Could not generate an invite link. Please try again.")

  defp error_message(:not_logged_in),
    do: gettext("Complete setup first, then you can generate an invite.")

  defp error_message({:recoverable, msg}) when is_binary(msg), do: msg
  defp error_message({:fatal, msg}) when is_binary(msg), do: msg
  defp error_message(_), do: gettext("Something went wrong.")
end
