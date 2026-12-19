defmodule FamichatWeb.HomeLive do
  use FamichatWeb, :live_view
  require Logger

  alias Famichat.Auth.{Identity, Sessions}

  alias Famichat.Accounts.FamilyContext
  alias Famichat.Auth.Onboarding
  alias Famichat.Auth.FamilyMembers
  alias Famichat.Chat
  alias Famichat.Chat.{Appearance, Membership}

  alias FamichatWeb.ConnHelpers

  import FamichatWeb.ChatComponents

  # Messages from one person that come within this time of each other are
  # shown as one group.
  @group_window_seconds 300
  @pause_seconds 30 * 60

  @impl true
  def mount(params, session, socket) do
    # The access token is read from the server-side session only. It must
    # never be accepted from the query string: URLs end up in browser history,
    # proxy logs and Referer headers.
    socket = assign(socket, :login_tag, ConnHelpers.login_tag(session))
    token = session["access_token"]
    candidate_family_id = params["switch_family"] || session["active_family_id"]

    with {:ok, {user_id, device_id}} <- ensure_token_valid(token),
         {:ok, user} <- Identity.fetch_user(user_id) do
      case FamilyContext.resolve(user_id, candidate_family_id) do
        {:ok, family, source} ->
          mount_with_family(
            socket,
            user,
            device_id,
            family,
            source,
            params["chat"]
          )

        {:error, :no_family} ->
          mount_without_family(socket, user, device_id)
      end
    else
      {:error, reason} when reason in [:expired, :missing_token] ->
        resume_or_sign_in(socket, session)

      {:error, _reason} ->
        sign_in(socket)
    end
  end

  defp sign_in(socket) do
    {:ok,
     push_navigate(socket, to: locale_path(socket, "/login"), replace: true)}
  end

  # Socket remounts skip plugs. Never mount any chat or accept its events
  # while waiting for the browser to check storage and refresh over HTTP.
  defp resume_or_sign_in(socket, session) do
    device = session["device_id"]

    if is_binary(device) and is_binary(session["refresh_token"]) do
      {:ok,
       socket
       |> assign(:device_id, device)
       |> attach_hook(:pending, :handle_event, fn _, _, socket ->
         {:halt, socket}
       end)
       |> render_with(&resume/1)}
    else
      sign_in(socket)
    end
  end

  defp resume(assigns) do
    ~H"""
    <div
      id="session-resume"
      class="ac-canvas ac-chat"
      phx-hook="SessionResume"
      data-entry="checking"
      data-login={@login_tag}
      data-device-id={@device_id}
      data-sign-in={locale_path(assigns, "/login")}
      data-resume={~p"/session/resume"}
    >
      <.device_entry user_locale={@user_locale} />
    </div>
    """
  end

  defp device_entry(assigns) do
    ~H"""
    <section id="device-entry" phx-update="ignore" tabindex="-1">
      <div id="link-waiting" class="ac-text-group">
        <div class="link-confirmation" aria-hidden="true">
          <Heroicons.check solid class="ac-icon" />
        </div>
        <div role="status" aria-atomic="true">
          <.typography tag="h1" size="2xl">
            {gettext("Device approved")}
          </.typography>
          <.typography>{gettext("Opening your chat…")}</.typography>
        </div>
        <details hidden>
          <summary>{gettext("Taking too long?")}</summary>
          <.typography>
            {gettext(
              "Keep FamiChat open on your other device. This chat will open automatically."
            )}
          </.typography>
          <a href={locale_path(assigns, "/logout")}>{gettext("Sign out")}</a>
        </details>
      </div>
      <div id="entry-prompt" class="ac-text-group">
        <.typography tag="h1" size="2xl">{app_name()}</.typography>
        <div role="status">
          <.typography id="entry-check">
            <span data-local-check>{gettext("Checking this device…")}</span>
            <span data-busy-tab hidden>{gettext(
              "Another FamiChat tab isn’t responding. Close that tab to continue here."
            )}</span>
            <span data-other-tab hidden>{gettext(
              "Finish linking in the other FamiChat tab. This tab will open your chat automatically."
            )}</span>
          </.typography>
          <.typography id="entry-error">
            {gettext("We couldn’t verify this browser. Try again.")}
          </.typography>
          <.typography id="entry-intro">
            {gettext(
              "Use your passkey here, then approve this app from the browser where you already chat."
            )}
          </.typography>
        </div>
      </div>
      <div id="link-new" class="ac-text-group">
        <button
          id="link-passkey"
          type="button"
          class="ac-primary-button"
          phx-hook="PasskeyLogin"
          data-link-new
        >
          {gettext("Link with passkey")}
        </button>
        <div hidden role="alert">
          {gettext("Something went wrong signing in. Try again.")}
        </div>
      </div>
      <div id="link-needed">
        <button type="button">{gettext("Link this device to start messaging")}</button>
      </div>
      <div id="entry-actions">
        <a href={locale_path(assigns, "/")}>{gettext("Try again")}</a>
        <a href={locale_path(assigns, "/logout")}>{gettext("Sign out")}</a>
      </div>
    </section>
    """
  end

  defp mount_with_family(socket, user, device_id, family, source, chat) do
    names = Map.get(FamilyMembers.family_names([family.id]), family.id, %{})
    family_members = other_people(names, user.id)
    is_admin = load_is_admin(user.id, family.id)
    all_memberships = FamilyContext.all_memberships(user.id)

    if connected?(socket), do: subscribe_to_updates(family.id, user.id)

    {:ok, conversations} = get_user_conversations(user.id, family.id)

    base_socket =
      socket
      |> assign_socket_state(user, device_id)
      |> assign(
        current_user: user,
        family: family,
        active_family_id: family.id,
        family_members: family_members,
        is_admin: is_admin,
        all_memberships: all_memberships,
        family_names: names,
        family_source: source,
        conversations: conversations,
        invite_url: nil,
        no_family: false
      )

    case initial_conversation(conversations, chat) do
      %{} = conversation ->
        result_socket =
          base_socket
          |> select_conversation(conversation)
          |> load_messages(conversation.id, user.id)

        if connected?(result_socket) do
          send(self(), :auto_connect)
        end

        {:ok, result_socket}

      nil ->
        {:ok,
         base_socket
         |> assign(
           conversation_id: nil,
           error_message: nil
         )
         |> assign_page_metadata(family.name)
         |> stream(:messages, [], reset: true)}
    end
  end

  defp subscribe_to_updates(family_id, user_id) do
    Phoenix.PubSub.subscribe(
      Famichat.PubSub,
      "family:#{family_id}:member_joined"
    )

    Chat.DeviceLink.subscribe(user_id)
    schedule_catch_up()
  end

  # An invitation can create a newer direct chat. Resolve the shared
  # thread only from this member's conversations, newest first.
  defp initial_conversation(conversations, "family") do
    Enum.find(
      conversations,
      List.first(conversations),
      &(&1.conversation_type == :family)
    )
  end

  defp initial_conversation(conversations, _chat), do: List.first(conversations)

  defp mount_without_family(socket, user, device_id) do
    {:ok,
     socket
     |> assign_socket_state(user, device_id)
     |> assign(
       current_user: user,
       family: nil,
       active_family_id: nil,
       family_members: [],
       is_admin: false,
       all_memberships: [],
       family_names: %{},
       family_source: nil,
       conversations: [],
       invite_url: nil,
       no_family: true,
       conversation_id: nil,
       error_message: nil
     )
     |> stream(:messages, [], reset: true)}
  end

  defp assign_socket_state(socket, user, device_id) do
    assign(socket,
      channel_joined: false,
      conversation_type: nil,
      user_id: user.id,
      device_id: device_id,
      test_username: nil,
      error_message: nil,
      # auth_token is intentionally NOT assigned — it must not appear in the DOM.
      # The channel bootstrap token is issued on demand via handle_event("connect-channel").
      topic: nil,
      security_reason: nil,
      security_action: nil,
      last_seen_message_id: nil,
      last_shown: nil,
      time_zone: browser_time_zone(socket),
      dev_mode: Application.get_env(:famichat, :environment) == :dev,
      show_welcome_prompt: false,
      welcome_message: "",
      pending_welcome_message: nil,
      welcome_saved: false
    )
  end

  # NOTE: verify_access_token/1 already checks device existence, user_id
  # ownership, revocation status, and trust window in a single DeviceStore
  # lookup. A second call to device_access_state/2 at mount time would fetch
  # the same DB row again with identical checks — so it is omitted here.
  #
  # device_access_state/2 is still used in handle_event("connect-channel")
  # because that check happens later at channel-join time, after the initial
  # mount, when the device state may have changed (e.g. revoked mid-session).
  defp ensure_token_valid(token) when is_binary(token) do
    with {:ok, %{user_id: user_id, device_id: device_id}} <-
           Sessions.verify_access_token(token) do
      {:ok, {user_id, device_id}}
    end
  end

  defp ensure_token_valid(_), do: {:error, :missing_token}

  defp get_user_conversations(user_id, family_id) do
    {:ok, Chat.list_family_conversations(user_id, family_id)}
  rescue
    e in Ecto.QueryError ->
      Logger.error(
        "Query error loading conversations for user #{user_id} family #{family_id}: #{Exception.message(e)}"
      )

      {:error, :db_error}
  end

  @impl true
  def handle_event(
        "save-appearance",
        %{"scope" => scope, "style" => style},
        socket
      ) do
    case Appearance.save(
           socket.assigns.user_id,
           socket.assigns.conversation_id,
           scope,
           style
         ) do
      {:ok, choices} ->
        reply = %{
          choices: choices,
          shared: Appearance.resolve(choices),
          inherited: Appearance.inherited(choices)
        }

        {:reply, reply, assign(socket, :appearance, choices)}

      {:error, _} ->
        {:reply, %{error: true}, socket}
    end
  end

  def handle_event("save-appearance", _, socket),
    do: {:reply, %{error: true}, socket}

  @impl true
  def handle_event("connect-channel", _params, socket) do
    if socket.assigns.channel_joined do
      {:noreply, push_event(socket, "disconnect_channel", %{})}
    else
      user_id = socket.assigns.user_id
      device_id = socket.assigns.device_id
      # socket.id is the LiveView socket ID — a stable identifier for this
      # specific LiveView process. Scoping the channel token to it means
      # the token cannot be replayed in a different LiveView session.
      live_socket_id = socket.id

      case Sessions.issue_channel_token(user_id, device_id, live_socket_id) do
        {:ok, channel_token} ->
          # Push the token to the hook. It is delivered over the
          # already-authenticated LiveView WebSocket — not in the DOM.
          {:noreply,
           push_event(socket, "connect_channel", %{channel_token: channel_token})}

        {:error, reason}
        when reason in [
               :revoked,
               :device_not_found,
               :trust_required,
               :trust_expired
             ] ->
          reason_text = reason_to_string(reason)

          {:noreply,
           socket
           |> assign(
             channel_joined: false,
             topic: nil,
             security_reason: reason_text,
             security_action: security_action_for_reason(reason_text),
             error_message: message_error_text(reason_text)
           )
           |> put_system_notice("Connection blocked: #{reason_text}.")}

        {:error, _reason} ->
          {:noreply,
           assign(socket,
             error_message:
               gettext("Something went wrong connecting. Try refreshing.")
           )}
      end
    end
  end

  # A page that still runs the old script (loaded before a deploy) pushes
  # these two events. The text comes from the submitted form, never from a
  # server copy of the input: that copy was the cause of dropped messages.
  @impl true
  def handle_event("update-message", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_event("send-message", %{"value" => text}, socket)
      when is_binary(text) do
    case String.trim(text) do
      "" -> {:noreply, socket}
      body -> {:noreply, push_event(socket, "send_message", %{"body" => body})}
    end
  end

  def handle_event("send-message", _params, socket), do: {:noreply, socket}

  # The browser hook asks for a fresh channel token when its connection
  # dropped. The token lives for one minute, so a reconnect needs a new one.
  @impl true
  def handle_event("channel-token", _params, socket) do
    case Sessions.issue_channel_token(
           socket.assigns.user_id,
           socket.assigns.device_id,
           socket.id
         ) do
      {:ok, channel_token} ->
        {:reply, %{channel_token: channel_token}, socket}

      {:error, _reason} ->
        {:reply, %{}, socket}
    end
  end

  @impl true
  def handle_event("device-link", message, socket) do
    case socket.assigns do
      %{user_id: user, device_id: device, conversation_id: chat}
      when is_binary(chat) ->
        {:reply, Chat.DeviceLink.exchange(user, device, message), socket}

      _ ->
        {:reply, %{status: :closed}, socket}
    end
  end

  # The client core in the page asks for an access token for the device API.
  # The reply goes over the signed-in LiveView socket, never into the DOM.
  @impl true
  def handle_event("api-token", _params, socket) do
    case Sessions.issue_access_token(
           socket.assigns.user_id,
           socket.assigns.device_id
         ) do
      {:ok, access_token} -> {:reply, %{access_token: access_token}, socket}
      {:error, _reason} -> {:reply, %{}, socket}
    end
  end

  # The hook got the server's reply for a message this person sent. Fetch it
  # from the log if the broadcast did not bring it.
  @impl true
  def handle_event("message_stored", %{"message_seq" => seq}, socket)
      when is_integer(seq) do
    {:noreply, catch_up_to(socket, seq)}
  end

  def handle_event("message_stored", _params, socket), do: {:noreply, socket}

  # The hook sends this when the browser tab becomes visible again.
  def handle_event("catch_up", _params, socket),
    do: {:noreply, catch_up(socket)}

  @impl true
  def handle_event("sign-out", _params, socket) do
    {:noreply, redirect(socket, to: locale_path(socket, "/logout"))}
  end

  @impl true
  def handle_event("reload-history", _params, socket) do
    {:noreply,
     socket
     |> assign(error_message: nil)
     |> load_messages(socket.assigns.conversation_id, socket.assigns.user_id)}
  end

  @impl true
  def handle_event("socket_error", %{"reason" => reason}, socket) do
    Logger.error("Socket error: #{inspect(reason)}")

    reason_text = reason_to_string(reason)

    error_text =
      if reason_text == "connection_error" and
           socket.assigns.security_reason == "revoked" do
        gettext("This device has been removed. Please sign in again.")
      else
        gettext("Something went wrong with the connection. Try refreshing.")
      end

    {:noreply,
     assign(
       socket,
       channel_joined: false,
       topic: nil,
       error_message: error_text
     )}
  end

  @impl true
  def handle_event("channel_joined", %{"topic" => topic}, socket) do
    Logger.info("Successfully joined channel: #{topic}")

    {:noreply,
     socket
     |> assign(channel_joined: true, error_message: nil, topic: topic)
     |> sync_incremental_messages(
       socket.assigns.conversation_id,
       socket.assigns.user_id
     )}
  end

  @impl true
  def handle_event("copied", _params, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("copy-failed", _params, socket) do
    {:noreply,
     assign(socket,
       error_message: gettext("Select the invite link to copy it.")
     )}
  end

  @impl true
  def handle_event("join_error", %{"reason" => reason}, socket) do
    Logger.error("Failed to join channel: #{inspect(reason)}")

    {:noreply,
     assign(
       socket,
       channel_joined: false,
       topic: nil,
       error_message:
         gettext("Something went wrong connecting. Try refreshing.")
     )}
  end

  @impl true
  def handle_event("channel_left", _params, socket) do
    {:noreply, assign(socket, channel_joined: false, topic: nil)}
  end

  # Recheck the current conversation on open. A family may contain people
  # who cannot read this chat, and a group can change while the tab is open.
  @impl true
  def handle_event("chat-details", _params, socket) do
    %{conversation_id: id, user_id: user_id} = socket.assigns

    case Membership.fetch(id, user_id) do
      {:ok, conversation} ->
        {:noreply,
         socket
         |> assign(
           :family_names,
           Map.get(
             FamilyMembers.family_names([conversation.family_id]),
             conversation.family_id,
             %{}
           )
         )
         |> assign(:all_memberships, FamilyContext.all_memberships(user_id))
         |> assign_audience(conversation)
         |> push_event("open-chat-details", %{})}

      {:error, :not_found} ->
        {:noreply, push_navigate(socket, to: locale_path(socket, "/"))}
    end
  end

  # A page that still runs an old script (loaded before a deploy) pushes the
  # text of a channel push. The channel pushes no text any more and the page
  # reads the log, so the event shows nothing.
  @impl true
  def handle_event("message_received", _payload, socket), do: {:noreply, socket}

  # A message was unsent (MSG-09). The list shows its tombstone in its place.
  # Only a message that is in the list changes: the list reads only rows
  # after the last seq it has seen, so it would not read the change again.
  @impl true
  def handle_event(
        "entry_erased",
        %{"message_id" => id, "inserted_at" => at},
        socket
      )
      when is_binary(id) and is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, timestamp, _offset} ->
        item =
          %{kind: :tombstone, id: id, inserted_at: timestamp}
          |> record_item(nil)
          |> Map.merge(%{
            local_time: local_time(timestamp, socket.assigns.time_zone),
            new_day: false,
            after_pause: false,
            group_start: true
          })

        {:noreply, stream_insert(socket, :messages, item, update_only: true)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("entry_erased", _payload, socket), do: {:noreply, socket}

  @impl true
  def handle_event("message_error", %{"reason" => reason}, socket) do
    Logger.error("Message error: #{inspect(reason)}")

    reason_text = reason_to_string(reason)

    {:noreply,
     socket
     |> assign(
       error_message: message_error_text(reason_text),
       security_reason: reason_text,
       security_action: security_action_for_reason(reason_text)
     )}
  end

  @impl true
  def handle_event("security_state_update", payload, socket) do
    reason = reason_to_string(payload["reason"])
    action = payload["action"] |> reason_to_string()

    {:noreply,
     socket
     |> assign(
       channel_joined: false,
       security_reason: reason,
       security_action: action,
       error_message: message_error_text(reason)
     )
     |> put_system_notice("Security state changed: #{reason} (#{action}).")}
  end

  @impl true
  def handle_event("generate_invite", _params, socket) do
    user = socket.assigns[:current_user]
    family = socket.assigns[:family]

    if is_nil(user) or is_nil(family) do
      {:noreply,
       assign(socket,
         error_message:
           gettext("You must be in a family to generate an invite.")
       )}
    else
      case Onboarding.issue_invite(user.id, %{
             family_id: family.id,
             role: "member"
           }) do
        {:ok, %{invite: invite_token}} ->
          invite_url =
            "#{FamichatWeb.Endpoint.url()}#{locale_path(socket, "/invites/#{invite_token}")}"

          {:noreply,
           socket
           |> assign(invite_url: invite_url, error_message: nil)
           |> assign(show_welcome_prompt: true, welcome_message: "")}

        {:error, reason} ->
          Logger.warning("[HomeLive] issue_invite error: #{inspect(reason)}")

          {:noreply,
           assign(socket,
             error_message: gettext("Could not generate invite link.")
           )}
      end
    end
  end

  @impl true
  def handle_event("submit-welcome-message", %{"message" => message}, socket) do
    message = String.trim(message)

    if message == "" do
      {:noreply, assign(socket, show_welcome_prompt: false)}
    else
      Process.send_after(self(), :reset_welcome_saved, 2000)

      {:noreply,
       socket
       |> assign(show_welcome_prompt: false)
       |> assign(welcome_saved: true)
       |> assign(pending_welcome_message: message)}
    end
  end

  @impl true
  def handle_event("skip-welcome-prompt", _params, socket) do
    {:noreply, assign(socket, show_welcome_prompt: false)}
  end

  # A live update can be lost (a dropped frame, a failed broadcast). Without
  # this timer the page would show the message only when the next one comes.
  # The page reads the log after its last message on a timer, and when the
  # browser tab becomes visible again.
  @impl true
  def handle_info(:catch_up, socket) do
    schedule_catch_up()
    {:noreply, catch_up(socket)}
  end

  @impl true
  def handle_info(:auto_connect, socket) do
    # Triggered on connected mount to join the channel without user interaction.
    # Reuses the same logic as handle_event("connect-channel").
    if socket.assigns.channel_joined do
      {:noreply, socket}
    else
      user_id = socket.assigns.user_id
      device_id = socket.assigns.device_id
      live_socket_id = socket.id

      case Sessions.issue_channel_token(user_id, device_id, live_socket_id) do
        {:ok, channel_token} ->
          {:noreply,
           push_event(socket, "connect_channel", %{channel_token: channel_token})}

        {:error, reason}
        when reason in [
               :revoked,
               :device_not_found,
               :trust_required,
               :trust_expired
             ] ->
          reason_text = reason_to_string(reason)

          {:noreply,
           socket
           |> assign(
             channel_joined: false,
             topic: nil,
             security_reason: reason_text,
             security_action: security_action_for_reason(reason_text),
             error_message: message_error_text(reason_text)
           )
           |> put_system_notice("Connection blocked: #{reason_text}.")}

        {:error, _reason} ->
          {:noreply,
           assign(socket,
             error_message:
               gettext("Something went wrong connecting. Try refreshing.")
           )}
      end
    end
  end

  @impl true
  def handle_info({:channel_push_confirmed, _ref}, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_info(%{event: "member_joined"}, socket) do
    case socket.assigns.conversation_type do
      nil ->
        {:noreply, open_first_conversation(socket)}

      "family" ->
        id = socket.assigns.active_family_id
        names = Map.get(FamilyMembers.family_names([id]), id, %{})
        members = other_people(names, socket.assigns.user_id)

        {:ok, conversations} =
          get_user_conversations(
            socket.assigns.user_id,
            socket.assigns.active_family_id
          )

        {:noreply,
         assign(socket,
           chat_members: members,
           family_names: names,
           family_members: members,
           conversations: conversations,
           invite_url: nil
         )}

      _ ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_info(:reset_welcome_saved, socket) do
    {:noreply, assign(socket, :welcome_saved, false)}
  end

  @impl true
  def handle_info(:device_link_changed, socket) do
    {:noreply, push_event(socket, "device-link-changed", %{})}
  end

  def handle_info(_msg, socket) do
    {:noreply, socket}
  end

  ## -- Order of shown messages -------------------------------------------------
  #
  # The page shows messages in `message_seq` order, which is the order of the
  # conversation log. A broadcast carries no text (the text is encrypted), so
  # the page never shows one directly: the hook says which seq is stored
  # (`message_stored`) and the page reads the missing part from the log.
  # Broadcasts that arrive out of order or not at all change nothing.

  defp schedule_catch_up do
    interval =
      Application.get_env(:famichat, :chat_catch_up_interval_ms, 10_000)

    Process.send_after(self(), :catch_up, interval)
  end

  defp catch_up(socket) do
    if socket.assigns.channel_joined do
      sync_incremental_messages(
        socket,
        socket.assigns.conversation_id,
        socket.assigns.user_id
      )
    else
      socket
    end
  end

  defp catch_up_to(socket, seq) do
    if seq > last_seen_seq(socket) do
      sync_incremental_messages(
        socket,
        socket.assigns.conversation_id,
        socket.assigns.user_id
      )
    else
      socket
    end
  end

  defp last_seen_seq(socket) do
    case socket.assigns.last_seen_message_id do
      seq when is_integer(seq) -> seq
      _ -> 0
    end
  end

  ## -- Welcome message injection ---------------------------------------------

  # Opens the user's first conversation when a new member makes one available.
  defp open_first_conversation(socket) do
    user_id = socket.assigns.user_id
    family_id = socket.assigns.active_family_id

    case get_user_conversations(user_id, family_id) do
      {:ok, [conversation | _]} ->
        result_socket =
          socket
          |> assign(show_welcome_prompt: false)
          |> select_conversation(conversation)
          |> maybe_send_welcome_message()
          |> load_messages(conversation.id, user_id)

        send(self(), :auto_connect)

        result_socket

      _ ->
        socket
    end
  end

  # The welcome text goes to the page's client core, which encrypts it like
  # any message the person types. The server never sends text for anyone.
  defp maybe_send_welcome_message(socket) do
    case socket.assigns[:pending_welcome_message] do
      message when is_binary(message) and message != "" ->
        socket
        |> assign(pending_welcome_message: nil)
        |> push_event("send_message", %{"body" => message})

      _ ->
        socket
    end
  end

  ## -- Family data loading ---------------------------------------------------

  defp other_people(names, my_id) do
    for {id, name} <- names, id != my_id, do: %{id: id, username: name}
  end

  defp load_is_admin(user_id, family_id) do
    FamilyMembers.member_role(family_id, user_id) == {:ok, :admin}
  end

  defp load_messages(socket, nil, _user_id), do: clear_messages(socket)

  defp load_messages(socket, conversation_id, user_id) do
    case Famichat.Chat.MessageService.get_conversation_messages_page(
           conversation_id,
           user_id,
           limit: 50
         ) do
      {:ok, %{messages: messages, next_cursor: next_cursor}} ->
        {shown, last_shown} =
          messages
          |> Enum.reject(&(&1.kind == :commit))
          |> Enum.map(&family_record(&1, user_id, socket.assigns.family_names))
          |> Enum.map_reduce(nil, &place(&1, &2, socket.assigns.time_zone))

        socket
        |> stream(:messages, shown, reset: true)
        |> assign(last_seen_message_id: next_cursor, last_shown: last_shown)

      {:error, _reason} ->
        clear_messages(socket)
    end
  end

  defp clear_messages(socket) do
    socket
    |> stream(:messages, [], reset: true)
    |> assign(last_seen_message_id: nil, last_shown: nil)
  end

  defp sync_incremental_messages(socket, conversation_id, user_id)
       when is_binary(conversation_id) and is_binary(user_id) do
    opts =
      [limit: 50]
      |> maybe_put_after(socket.assigns.last_seen_message_id)

    case Famichat.Chat.MessageService.get_conversation_messages_page(
           conversation_id,
           user_id,
           opts
         ) do
      {:ok, %{messages: []}} ->
        socket

      {:ok, %{messages: messages, next_cursor: next_cursor} = page} ->
        updated_socket =
          messages
          |> Enum.reject(&(&1.kind == :commit))
          |> Enum.reduce(socket, fn msg, acc ->
            show_message(
              acc,
              family_record(msg, user_id, acc.assigns.family_names)
            )
          end)

        updated_socket =
          assign(updated_socket,
            last_seen_message_id:
              next_cursor || socket.assigns.last_seen_message_id
          )

        # More than one page was missed: read on until the end of the log.
        if page.has_more and is_integer(next_cursor) do
          sync_incremental_messages(updated_socket, conversation_id, user_id)
        else
          updated_socket
        end

      {:error, _reason} ->
        socket
    end
  end

  defp sync_incremental_messages(socket, _conversation_id, _user_id), do: socket

  defp put_system_notice(socket, body) do
    show_message(socket, %{
      id: "sys-#{System.unique_integer([:positive])}",
      seq: nil,
      body: body,
      timestamp: DateTime.utc_now(),
      outgoing: false,
      system_message: true,
      sender_id: nil,
      sender_name: "System",
      client_message_id: nil
    })
  end

  # A change to a group's members (MEM-05), shown as a system line.
  defp family_record(msg, user_id, names) do
    record_item(
      Map.merge(msg, %{
        sender: person(names, msg.sender_id),
        subject: person(names, Map.get(msg, :subject_id))
      }),
      user_id
    )
  end

  defp person(names, id), do: %{id: id, username: names[id]}

  defp record_item(%{kind: :system} = msg, user_id) do
    %{
      id: "msg-#{msg.id}",
      seq: nil,
      body: member_event_text(msg, user_id),
      timestamp: msg.inserted_at,
      outgoing: false,
      system_message: true,
      sender_id: nil,
      sender_name: "System",
      client_message_id: nil
    }
  end

  # An erased entry (unsent, or its group closed).
  defp record_item(%{kind: :tombstone} = msg, _user_id) do
    %{
      id: "msg-#{msg.id}",
      seq: nil,
      body: gettext("Message removed"),
      timestamp: msg.inserted_at,
      outgoing: false,
      system_message: true,
      sender_id: nil,
      sender_name: "System",
      client_message_id: nil
    }
  end

  # An encrypted message: the server has no text. The page's client core
  # fills the text from what this device opened (see `encrypted_chat.js`).
  defp record_item(%{kind: :application} = msg, user_id) do
    %{
      record_item(%{msg | kind: :plain}, user_id)
      | body: nil,
        seq: msg.message_seq
    }
  end

  defp record_item(msg, user_id) do
    %{
      id: "msg-#{msg.id}",
      seq: nil,
      body: msg.content,
      timestamp: msg.inserted_at,
      outgoing: msg.sender_id == user_id,
      system_message: false,
      sender_id: msg.sender_id,
      sender_name: sender_name_for_record(msg, user_id),
      client_message_id: msg.client_message_id
    }
  end

  ## -- How a message is placed in the list --------------------------------------
  #
  # A message only ever goes on the end of the list, so its place depends on
  # one thing: the message shown before it (`last_shown`). `place/3` adds what
  # the template needs:
  #
  #   * `group_start` - the first message of a group. A group is the messages
  #     of one person that come close together. Only its first shows the name.
  #   * `after_pause` - a gap worth marking even with individual times off.
  #   * `new_day` - the first message of a day, in the reader's time zone. It
  #     gets a date line.
  #   * `local_time` - the time in the reader's time zone. It is nil before the
  #     browser has told us the zone; no time is better than a wrong time.

  defp show_message(socket, item) do
    {shown, last_shown} =
      place(item, socket.assigns.last_shown, socket.assigns.time_zone)

    socket
    |> stream_insert(:messages, shown)
    |> assign(last_shown: last_shown)
  end

  defp place(item, last_shown, time_zone) do
    local_time = local_time(item.timestamp, time_zone)
    day = local_time && DateTime.to_date(local_time)
    new_day = not is_nil(day) and (is_nil(last_shown) or last_shown.day != day)

    gap = time_since_last(item, last_shown)

    group_start =
      new_day or is_nil(last_shown) or item.system_message or
        last_shown.sender_id != item.sender_id or gap > @group_window_seconds

    shown =
      Map.merge(item, %{
        local_time: local_time,
        new_day: new_day,
        after_pause: pause?(item, new_day, gap),
        group_start: group_start
      })

    {shown, %{sender_id: item.sender_id, timestamp: item.timestamp, day: day}}
  end

  defp time_since_last(_, nil), do: 0

  defp time_since_last(item, last),
    do: DateTime.diff(item.timestamp, last.timestamp)

  defp pause?(%{system_message: false}, false, gap), do: gap >= @pause_seconds
  defp pause?(_, _, _), do: false

  defp local_time(_timestamp, nil), do: nil

  defp local_time(timestamp, time_zone),
    do: DateTime.shift_zone!(timestamp, time_zone, Tzdata.TimeZoneDatabase)

  # The browser sends its time zone when the LiveView connects (see
  # `assets/js/app.js`). The first, static render does not have it. A zone
  # that the server does not know is read as UTC.
  defp browser_time_zone(socket) do
    if connected?(socket) do
      zone = get_connect_params(socket)["timezone"]

      if is_binary(zone) and Tzdata.zone_exists?(zone),
        do: zone,
        else: "Etc/UTC"
    end
  end

  ## -- What the template asks ---------------------------------------------------

  # The family may contain people outside this conversation. Derive the
  # audience and appearance from the same membership as the channel.
  defp select_conversation(socket, conversation) do
    socket
    |> assign_audience(conversation)
    |> assign(
      :appearance,
      Appearance.choices(conversation, socket.assigns.family)
    )
  end

  defp assign_audience(socket, conversation) do
    %{family: family, user_id: user_id} = socket.assigns
    members = Membership.list(conversation)

    others =
      for m <- members,
          m.user_id != user_id,
          do: %{
            id: m.user_id,
            username:
              socket.assigns.family_names[m.user_id] || gettext("Member")
          }

    type = conversation.conversation_type

    title =
      case {type, others} do
        {:direct, [other]} -> other.username || gettext("Direct chat")
        {:self, _} -> gettext("Notes to myself")
        {:group, _} -> conversation.metadata["name"]
        _ -> family.name
      end

    socket
    |> assign(
      conversation_id: conversation.id,
      conversation_type: Atom.to_string(type),
      chat_title: title,
      chat_members: others,
      group_admin: group_admin?(conversation, members, user_id)
    )
    |> assign_page_metadata(title)
  end

  defp group_admin?(
         %{conversation_type: :group, closed_at: nil},
         members,
         user_id
       ) do
    Enum.any?(members, &(&1.user_id == user_id and &1.role == :admin))
  end

  defp group_admin?(_, _, _), do: false

  defp message_side(%{system_message: true}), do: "system"
  defp message_side(%{outgoing: true}), do: "outgoing"
  defp message_side(_message), do: "incoming"

  # A name above a message is needed only when more than one other person
  # can write here, and only on the first message of a group.
  defp sender_label(
         %{group_start: true, outgoing: false, system_message: false} = message,
         [_, _ | _]
       ),
       do: message.sender_name

  defp sender_label(_message, _family_members), do: nil

  defp member_event_text(%{event: :left} = msg, user_id),
    do: "#{person_name(msg.subject, user_id)} left"

  defp member_event_text(%{event: :renamed} = msg, user_id),
    do: "#{person_name(msg.sender, user_id)} renamed the group"

  defp member_event_text(%{event: :closed} = msg, user_id),
    do: "#{person_name(msg.sender, user_id)} closed the group"

  defp member_event_text(%{event: event} = msg, user_id) do
    object =
      if msg.subject_id == user_id,
        do: "you",
        else: person_name(msg.subject, user_id)

    "#{person_name(msg.sender, user_id)} #{event} #{object}"
  end

  defp person_name(%{id: user_id}, user_id), do: "You"
  defp person_name(%{username: name}, _user_id) when is_binary(name), do: name
  defp person_name(_person, _user_id), do: "Family Member"

  defp sender_name_for_record(msg, user_id) do
    cond do
      msg.sender_id == user_id ->
        "Me"

      is_map(msg.sender) and is_binary(msg.sender.username) ->
        msg.sender.username

      true ->
        gettext("Member")
    end
  end

  defp message_error_text("device_revoked"),
    do: gettext("This device has been removed. Please sign in again.")

  defp message_error_text("revoked"),
    do: gettext("This device has been removed. Please sign in again.")

  defp message_error_text("conversation_closed"),
    do: gettext("This group is closed. New messages cannot be sent.")

  defp message_error_text("message_too_large"),
    do: gettext("This message is too long to send.")

  defp message_error_text(_reason),
    do: gettext("Something went wrong. Try refreshing.")

  defp security_action_for_reason("device_revoked"), do: "reauth_required"
  defp security_action_for_reason("revoked"), do: "reauth_required"

  defp security_action_for_reason(_), do: nil

  defp reason_to_string(nil), do: ""
  defp reason_to_string(reason) when is_binary(reason), do: reason
  defp reason_to_string(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_to_string(reason), do: inspect(reason)

  # Human-friendly labels for security state banners shown to end users.
  defp security_reason_display("device_revoked"),
    do: gettext("This device has been removed. Please sign in again.")

  defp security_reason_display("revoked"),
    do: gettext("This device has been removed. Please sign in again.")

  defp security_reason_display(_),
    do: gettext("Something needs attention. Try refreshing.")

  defp maybe_put_after(opts, nil), do: opts
  defp maybe_put_after(opts, ""), do: opts

  defp maybe_put_after(opts, after_cursor),
    do: Keyword.put(opts, :after, after_cursor)

  defp family_navigation(assigns) do
    labels =
      FamilyContext.labels(
        for m <- assigns.memberships, do: {m.family.id, m.family.name}
      )

    assigns = assign(assigns, :labels, labels)

    ~H"""
    <div
      :if={
        length(@memberships) > 1 ||
          Application.get_env(:famichat, :registration_open, false)
      }
      class="ac-text-group"
    >
      <%= if length(@memberships) > 1 do %>
        <.typography tag="p" size="1xs" color="deemphasized">
          {gettext("Your families")}
        </.typography>
        <form
          method="post"
          action={locale_path(assigns, "/families/switch")}
          class="flex gap-1xs flex-wrap"
        >
          <input
            type="hidden"
            name="_csrf_token"
            value={Plug.CSRFProtection.get_csrf_token()}
          />
          <button
            :for={%{family: family} <- @memberships}
            type="submit"
            name="family_id"
            value={family.id}
            class="ac-chip"
            disabled={family.id == @active}
            aria-current={if family.id == @active, do: "true"}
          >
            <.typography tag="span" size="1xs" color="main">
              <bdi>{@labels[family.id]}</bdi>
            </.typography>
          </button>
        </form>
      <% end %>
      <.pill_button
        :if={Application.get_env(:famichat, :registration_open, false)}
        kind="secondary"
        href={locale_path(assigns, "/families/new")}
      >
        {gettext("Add a new family")}
      </.pill_button>
    </div>
    """
  end
end
