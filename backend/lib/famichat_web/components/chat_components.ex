defmodule FamichatWeb.ChatComponents do
  @moduledoc """
  The repeated parts of the chat page: a message, a notice and a button.

  `FamichatWeb.HomeLive` is the only user. The styles are in
  `assets/css/_chat.css`.
  """
  use FamichatWeb, :html

  alias Famichat.Chat.Appearance
  alias Famichat.Chat.DeviceLink

  attr :title, :string, required: true
  attr :type, :string, required: true
  attr :family, :string, required: true
  attr :others, :list, required: true

  @spec chat_heading(map()) :: Phoenix.LiveView.Rendered.t()
  def chat_heading(assigns) do
    assigns =
      assigns
      |> assign(:faces, Enum.take(assigns.others, 2))
      |> assign(:count, length(assigns.others) + 1)

    ~H"""
    <div class="ac-chat-title">
      <div :if={@faces != []} class="ac-chat-faces" aria-hidden="true">
        <.monogram :for={person <- @faces} name={person.username} />
      </div>
      <div class="ac-chat-heading">
        <.typography
          id="chat-title"
          tag="h1"
          size="md"
          color="main"
          class="ac-chat-name"
        >
          <bdi>{@title}</bdi>
        </.typography>
        <.typography tag="p" size="2xs" color="deemphasized">
          <bdi :if={@type != "family"}>{@family}</bdi>
          <%= if @type == "group" do %>
            ·
          <% end %>
          <%= if @type in ["family", "group"] do %>
            {ngettext("%{count} member", "%{count} members", @count)}
          <% end %>
        </.typography>
      </div>
      <Heroicons.chevron_right class="ac-icon ac-chat-chevron" aria-hidden="true" />
      <button
        type="button"
        class="ac-chat-details-trigger"
        aria-haspopup="dialog"
        aria-controls="chat-details"
        aria-label={gettext("Conversation details for %{name}", name: @title)}
        phx-click="chat-details"
      />
    </div>
    """
  end

  attr :title, :string, required: true
  attr :me, :string, required: true
  attr :others, :list, required: true

  slot :inner_block

  @spec chat_details(map()) :: Phoenix.LiveView.Rendered.t()
  def chat_details(assigns) do
    ~H"""
    <dialog
      id="chat-details"
      class="ac-compact-dialog"
      aria-labelledby="chat-details-title"
      phx-mounted={JS.ignore_attributes("open")}
    >
      <form method="dialog">
        <.typography tag="h2" id="chat-details-title" size="1xl" color="main">
          <bdi>{@title}</bdi>
        </.typography>
        <button type="submit" class="ac-icon-button" aria-label={gettext("Close")}>
          <Heroicons.x_mark class="ac-icon" />
        </button>
      </form>
      <ul aria-label={gettext("Members")}>
        <li :for={person <- @others} :key={person.id}>
          <.monogram name={person.username} />
          <.typography tag="span" size="md" color="main">
            <bdi>{person.username || gettext("Member")}</bdi>
          </.typography>
          <button
            type="button"
            data-check-person={person.id}
            data-name={person.username || gettext("Member")}
            aria-label={
              gettext("Compare with %{name}",
                name: person.username || gettext("Member")
              )
            }
            aria-haspopup="dialog"
            aria-controls="contact-check"
          >
            <.typography tag="span" size="1xs" color="main">
              {gettext("Check identity")}
            </.typography>
          </button>
        </li>
        <li>
          <.monogram name={@me} />
          <.typography tag="span" size="md" color="main">
            <bdi>{gettext("%{name} (you)", name: @me)}</bdi>
          </.typography>
        </li>
      </ul>
      {render_slot(@inner_block)}
      <div class="ac-text-group">
        <button
          id="chat-times"
          type="button"
          aria-pressed="false"
          aria-controls="messages-list"
          phx-click={
            JS.toggle_attribute({"aria-pressed", "true", "false"},
              to: "#chat-times"
            )
          }
        >
          <.typography tag="span" size="1xs" color="main">
            {gettext("Show all message times")}
          </.typography>
          <Heroicons.check class="ac-icon" />
        </button>
        <button
          id="chat-mark-read"
          type="button"
          hidden
          phx-mounted={JS.ignore_attributes("hidden")}
        >
          <.typography tag="span" size="1xs" color="main">
            {gettext("Mark as read")}
          </.typography>
        </button>
      </div>
    </dialog>
    <dialog
      id="contact-check"
      class="ac-compact-dialog"
      phx-update="ignore"
      aria-labelledby="contact-title"
    >
      <div>
        <div data-contact-heading>
          <.typography tag="h2" id="contact-title" size="1xl" color="main">
            {gettext("Check identity")} · <bdi data-person></bdi>
          </.typography>
          <button
            type="button"
            class="ac-icon-button"
            aria-label={gettext("Close")}
            data-dismiss
          >
            <Heroicons.x_mark class="ac-icon" />
          </button>
        </div>
        <div role="status" aria-live="polite">
          <div data-result="loading">
            {gettext("Checking the current devices…")}
          </div>
          <div data-result="unchecked" hidden>
            {gettext("Not checked on this device")}
          </div>
          <div data-result="checked" hidden>
            {gettext("Checked on this device")}
          </div>
          <div data-result="changed" hidden>
            {gettext(
              "Your devices or theirs have changed. Compare again to resume sending."
            )}
          </div>
          <div data-result="paused" hidden>
            {gettext("Sending paused. Check again before resuming queued messages.")}
          </div>
          <div data-result="matched" hidden>
            {gettext("The codes match. Confirm to finish.")}
          </div>
          <div data-result="different" hidden>
            {gettext("These codes differ. Sending is paused on this device.")}
          </div>
          <div data-result="unreadable" hidden>
            {gettext("Couldn’t read that code. Try another photo.")}
          </div>
          <div data-result="reader" hidden>
            {gettext("Couldn’t scan. Try again or compare on a call.")}
          </div>
          <div data-result="failed" hidden>
            {gettext(
              "We couldn’t confirm these devices. Reopen this check when you’re both connected."
            )}
          </div>
          <div data-result="unsaved" hidden>
            {gettext(
              "Couldn’t save the pause. Don’t send anything until you check again."
            )}
          </div>
        </div>
        <div data-compare hidden>
          <.typography tag="p" size="1xs" color="main">
            {gettext(
              "Choose each other in chat details. Scan their code in person or compare every group on a call you trust. Never compare inside this chat."
            )}
          </.typography>
          <canvas role="img" aria-label={gettext("Your comparison code")}></canvas>
          <label data-scan>{gettext("Scan their code")}<input
            type="file"
            accept="image/*"
            capture="environment"
          /></label>
          <details data-call>
            <summary>{gettext("Compare on a call")}</summary>
            <bdi data-fingerprint dir="ltr"></bdi>
          </details>
          <button type="button" data-match hidden>
            <span data-normal>{gettext("Every group matches")}</span>
            <span data-resume hidden>{gettext("Confirm and resume sending")}</span>
          </button>
          <button type="button" data-differ>{gettext("Codes differ — pause sending")}</button>
          <.typography tag="p" size="1xs" color="main">
            {gettext(
              "This checks both of your current device lists here. Other people in the chat are checked separately."
            )}
          </.typography>
        </div>
      </div>
    </dialog>
    <.device_link me={@me} />
    """
  end

  @doc "A polite status that follows its parent's text alignment and direction."
  slot :problem, required: true do
    attr :name, :string, required: true

    attr :icon, :atom,
      required: true,
      values: [
        :camera_off,
        :mic_off,
        :photo,
        :qr_code,
        :clipboard,
        :shield
      ]
  end

  slot :action

  @spec recovery(map()) :: Phoenix.LiveView.Rendered.t()
  def recovery(assigns) do
    ~H"""
    <div class="ac-recovery" role="status" aria-atomic="true">
      <div :for={problem <- @problem} data-problem={problem.name} hidden>
        <span class="ac-recovery-icon" aria-hidden="true">
          <%= case problem.icon do %>
            <% :camera_off -> %>
              <svg viewBox="0 0 24 24">
                <path d="M3 3l18 18M9 4l.5-1h5l2 3H20a2 2 0 0 1 2 2v9M17 20H4a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h2M8.6 11.6A4 4 0 0 0 14 17M12 9a4 4 0 0 1 4 4" />
              </svg>
            <% :mic_off -> %>
              <svg viewBox="0 0 24 24">
                <path d="M3 3l18 18M9 5a3 3 0 0 1 6 0v6M9 9v3a3 3 0 0 0 5 2.2M5 11v1a7 7 0 0 0 12 4.9M19 11v1q0 1-.3 2M12 19v3" />
              </svg>
            <% :photo -> %>
              <Heroicons.photo />
            <% :qr_code -> %>
              <Heroicons.qr_code />
            <% :clipboard -> %>
              <Heroicons.clipboard_document />
            <% :shield -> %>
              <Heroicons.shield_exclamation />
          <% end %>
        </span>
        <.typography tag="span" size="1xs" color="main">
          {render_slot(problem)}
        </.typography>
      </div>
      {render_slot(@action)}
    </div>
    """
  end

  defp link_art(assigns) do
    ~H"""
    <div class="link-art" aria-hidden="true">
      <div class="link-laptop"><i></i></div>
      <div class="link-phone"><i></i></div>
      <div class="link-heart"></div>
    </div>
    """
  end

  attr :step, :string, default: nil
  attr :disabled, :boolean, default: false
  @spec qr_shortcut(map()) :: Phoenix.LiveView.Rendered.t()
  def qr_shortcut(assigns) do
    ~H"""
    <button
      type="button"
      class="ac-icon-button"
      data-qr-show
      disabled={@disabled}
      data-link-step={@step}
      aria-label={gettext("Show QR code")}
      title={gettext("Show QR code")}
    >
      <Heroicons.qr_code class="ac-icon" aria-hidden="true" />
    </button>
    """
  end

  attr :me, :string, default: nil
  attr :home, :string, default: nil
  @spec qr_sign_in(map()) :: Phoenix.LiveView.Rendered.t()
  def qr_sign_in(assigns) do
    ~H"""
    <dialog
      id="qr-sign-in"
      data-comparison
      phx-update="ignore"
      data-home={@home}
      aria-labelledby="qr-title"
    >
      <div class="qr-lens" hidden aria-hidden="true">
        <video playsinline muted></video>
        <div class="qr-frame"></div>
      </div>
      <div class="link-shell">
        <header>
          <button
            type="button"
            class="ac-icon-button"
            aria-label={gettext("Close")}
            data-qr-close
          >
            <Heroicons.x_mark class="ac-icon" aria-hidden="true" />
          </button>
          <bdi>{@me || gettext("Sign in")}</bdi>
          <.qr_shortcut />
        </header>
        <div class="link-body">
          <.link_art />
          <canvas hidden role="img" aria-label={gettext("Sign-in QR code")}></canvas>
          <div class="link-copy ac-text-group" aria-live="polite" aria-atomic="true">
            <.typography tag="h2" id="qr-title" size="1xl" color="main">
              <span hidden data-when="show">{gettext("Scan with FamiChat")}</span>
              <span hidden data-when="scan">{gettext("Scan QR code")}</span>
              <span hidden data-when="pair">{gettext("Checking the code…")}</span>
              <span hidden data-when="wait">{gettext("Waiting for approval")}</span>
              <span hidden data-when="review">{gettext("Approve this sign-in?")}</span>
              <span hidden data-when="approved">{gettext("Device approved")}</span>
              <span hidden data-when="confirm" data-qr-name>{gettext(
                "Sign in as %{name}?",
                name: "{name}"
              )}</span>
              <span hidden data-when="finish">{gettext("Signing you in…")}</span>
              <span hidden data-when="camera">{gettext("Camera unavailable")}</span>
              <span hidden data-when="invalid">{gettext("Use a new sign-in code")}</span>
              <span hidden data-when="same">{if @me,
                do: gettext("Both devices are signed in"),
                else: gettext("Both devices are signed out")}</span>
              <span hidden data-when="expired">{gettext("Code expired")}</span>
              <span hidden data-when="closed">{gettext("Sign-in stopped")}</span>
              <span hidden data-when="failed">{gettext("Couldn’t finish signing in")}</span>
            </.typography>
            <strong
              hidden
              data-when="review wait"
              data-qr-digits
              data-digits
              dir="ltr"
              role="img"
            ></strong>
            <.typography size="md" color="deemphasized">
              <span hidden data-when="show">{if @me,
                do:
                  gettext(
                    "On the new device, choose “Scan QR code” on the sign-in screen."
                  ),
                else:
                  gettext(
                    "On your signed-in device, open your profile, then “Sign in on another device”."
                  )}</span>
              <span hidden data-when="scan">{if @me,
                do:
                  gettext(
                    "Tap the QR icon on the other sign-in screen, then scan the code here."
                  ),
                else:
                  gettext(
                    "On your signed-in device, open your profile, choose “Sign in on another device”, then tap the QR icon."
                  )}</span>
              <span hidden data-when="review">{gettext(
                "Only approve if you see this number on your own device. It will receive future messages."
              )}</span>
              <span hidden data-when="wait">{gettext(
                "Check that the numbers match, then approve on your other device."
              )}</span>
              <span hidden data-when="approved">{gettext(
                "Finish signing in on your other device."
              )}</span>
              <span hidden data-when="confirm">{gettext(
                "Continue only if this is you."
              )}</span>
              <span hidden data-when="camera">{gettext(
                "Tap the QR icon to show a code for your other device."
              )}</span>
              <span hidden data-when="same">{if @me,
                do: gettext("Start on a signed-out screen."),
                else: gettext("Use a device where you already chat.")}</span>
              <span hidden data-when="failed">{gettext(
                "Check your connection and try again."
              )}</span>
            </.typography>
          </div>
          <div class="link-actions">
            <button
              hidden
              data-when="show camera invalid expired failed closed"
              type="button"
              data-qr-scan
              class="link-primary"
            >
              <Heroicons.camera class="ac-icon" aria-hidden="true" />
              {gettext("Scan QR code")}
            </button>
            <button
              hidden
              data-when="review"
              type="button"
              data-qr-approve
              class="link-primary"
            >{gettext("Approve")}</button>
            <button
              hidden
              data-when="confirm"
              type="button"
              data-qr-confirm
              class="link-primary"
            >{gettext("Sign in")}</button>
            <button hidden data-when="review" type="button" data-qr-deny>{gettext(
              "Deny"
            )}</button>
            <button hidden data-when="approved" type="button" data-qr-done>{gettext(
              "Back to chat"
            )}</button>
          </div>
        </div>
      </div>
    </dialog>
    """
  end

  attr :me, :string, required: true

  defp device_link(assigns) do
    assigns = assign(assigns, :qr_login, DeviceLink.enabled?())

    ~H"""
    <.qr_sign_in :if={@qr_login} me={@me} />
    <dialog
      id="device-link"
      phx-update="ignore"
      aria-labelledby="link-title"
      aria-describedby="link-guide"
    >
      <div class="link-shell">
        <header>
          <button
            type="button"
            class="ac-icon-button"
            aria-label={gettext("Back")}
            data-link-back
            hidden
          >
            <Heroicons.chevron_left class="ac-icon" />
          </button>
          <bdi>{@me}</bdi>
          <.qr_shortcut :if={@qr_login} step="guide" />
          <button
            type="button"
            class="ac-icon-button"
            aria-label={gettext("Close")}
            data-link-close
          >
            <Heroicons.x_mark class="ac-icon" />
          </button>
        </header>
        <div class="link-body">
          <.link_art />
          <video data-link-step="scan" playsinline muted aria-hidden="true" hidden></video>
          <div data-link-output hidden>
            <canvas aria-label={gettext("Device linking code")} role="img"></canvas>
          </div>
          <div
            class="link-copy ac-text-group"
            tabindex="-1"
            role="group"
            aria-labelledby="link-title"
            aria-describedby="link-guide"
          >
            <.typography tag="h2" id="link-title" size="1xl" color="main">
              <span data-link-step="scan-check" hidden>{gettext(
                "Checking the code…"
              )}</span>
              <span data-link-step="live-qr" hidden>{gettext("Scan with FamiChat")}</span>
              <span data-link-step="camera-found" hidden>{gettext(
                "Is the new screen yours?"
              )}</span>
              <span data-link-step="scan-review" hidden>{gettext(
                "Allow this device?"
              )}</span>
              <span data-link-step="scan-wait" hidden>{gettext(
                "Waiting for approval"
              )}</span>
              <span data-link-step="starting" hidden>{gettext("Link this device")}</span>
              <span data-link-step="found" hidden>{gettext("Did you just sign in?")}</span>
              <span data-link-step="answering" hidden>{gettext(
                "Check the new screen"
              )}</span>
              <span data-link-step="compare-new compare-trusted" hidden>{gettext(
                "Do the numbers match?"
              )}</span>
              <span data-link-step="confirmed" hidden>{gettext(
                "Approve on your other device"
              )}</span>
              <span data-link-step="approved" hidden>{gettext("Device approved")}</span>
              <span data-link-step="occupied" hidden>{gettext(
                "Another request is open"
              )}</span>
              <span data-link-step="limited" hidden>{gettext(
                "Number comparison is paused"
              )}</span>
              <span data-link-step="stopped" hidden>{gettext("Linking stopped")}</span>
              <span data-link-step="scan">{gettext("Scan QR code")}</span>
              <span data-link-step="request">{gettext("Link this browser")}</span>
              <span data-link-step="qr">{gettext("Scan on your other device")}</span>
              <span data-link-step="return">{gettext("Finish linking")}</span>
              <span data-link-step="guide">{gettext("Sign in on another device")}</span>
              <span data-link-step="approve">{gettext("Read a linking code")}</span>
              <span data-link-step="review">{gettext("Add the new browser?")}</span>
              <span data-link-step="response">{gettext("Return to the new browser")}</span>
              <span data-link-step="help">{gettext("Can’t use your other device?")}</span>
            </.typography>
            <div id="link-guide">
              <.typography size="md" color="deemphasized">
                <span data-manual-guide="approve" hidden>{gettext(
                  "Paste the request from the new browser."
                )}</span>
                <span data-manual-guide="return" hidden>{gettext(
                  "Paste the approval from your other browser."
                )}</span>
                <span data-instructions>
                  <span data-link-step="live-qr" hidden>{gettext(
                    "On your other device, open FamiChat and tap “Review device”, then “Scan QR code”. Keep this code private."
                  )}</span>
                  <span data-link-step="camera-found" hidden>{gettext(
                    "Scan only the FamiChat code on your own screen. Never scan a code someone sent you."
                  )}</span>
                  <span data-link-step="scan-review" hidden>{gettext(
                    "Only approve if you scanned your own screen. This device will receive future messages only."
                  )}</span>
                  <span data-link-step="scan-wait" hidden>{gettext(
                    "Approve on the device you used to scan the code. This screen will open your chat automatically."
                  )}</span>
                  <span data-link-step="limited">{gettext(
                    "Too many requests. You can still show a QR code or copy your request. “Try again” will appear within three minutes."
                  )}</span>
                  <span data-link-step="occupied" hidden>{gettext(
                    "Finish or close the other request first. If that screen is gone, wait up to three minutes, or use QR or paste below."
                  )}</span>
                  <span data-link-step="starting">{gettext(
                    "Open FamiChat where you already chat. Tap “Review device”, then “Compare numbers”."
                  )}</span>
                  <span data-link-step="found">{gettext(
                    "Only continue if you just signed in on another device you control."
                  )}</span>
                  <span data-link-step="answering" hidden>{gettext(
                    "Open FamiChat on the new device to get the number. Then come back here."
                  )}</span>
                  <span data-link-step="compare-new" hidden>{gettext(
                    "Check the number on your other screen. Only continue if you see the same six digits."
                  )}</span>
                  <span data-link-step="compare-trusted" hidden>{gettext(
                    "Check the other screen. The new device will receive future messages only."
                  )}</span>
                  <span data-link-step="confirmed" hidden>{gettext(
                    "Keep this screen open until you approve the matching number where you already chat."
                  )}</span>
                  <span data-link-step="approved">{gettext(
                    "Go back to the new device. Keep this chat open until the chat opens there."
                  )}</span>
                  <span data-link-step="stopped">{gettext(
                    "Start again to compare a fresh number."
                  )}</span>

                  <span data-link-step="scan">{gettext(
                    "Center the code on the other screen in the frame."
                  )}</span>
                  <span data-link-step="qr">{gettext(
                    "On your other device, open your profile, choose “Sign in on another device”, then “Other methods”."
                  )}</span>
                  <span data-link-step="request">{gettext(
                    "On your other device, open your profile and choose “Sign in on another device”."
                  )}</span>
                  <span data-link-step="return">
                    <span data-return-guide="clipboard" hidden>{gettext(
                      "In your other profile menu, choose “Sign in on another device”, then “Other methods”. Paste the request there."
                    )}</span>
                    <span data-return-guide="qr">{gettext(
                      "Scan the approval on your original device, choose its image or paste the approval here."
                    )}</span>
                  </span>
                  <span :if={@qr_login} data-link-step="guide">
                    {gettext(
                      "Tap the QR icon on the other sign-in screen, then scan the code here."
                    )}
                  </span>
                  <span data-link-step="approve">{gettext(
                    "Scan the new device’s QR code or paste its request here. If you closed the request, open it again on the new device."
                  )}</span>
                  <span data-link-step="review">{gettext(
                    "Only approve a request you made yourself. The new browser will receive future messages, not your history."
                  )}</span>
                  <span data-link-step="response">{gettext(
                    "On the new device, tap “Continue after approval” if its QR code is still visible. Scan or paste this approval there. Keep it private."
                  )}</span>
                  <span data-link-step="help">{gettext(
                    "If you added FamiChat to your Home Screen, try the browser you used before. Without a browser that still has your chat, you can’t approve this one yet."
                  )}</span>
                </span>
              </.typography>
            </div>
          </div>
          <div
            data-digits
            dir="ltr"
            role="img"
            data-link-step="compare-new compare-trusted confirmed approved"
            hidden
          >
          </div>
          <div data-manual hidden>
            <.typography id="link-hint" size="1xs" color="deemphasized">
              {gettext("Use your browser’s copy or paste menu.")}
            </.typography>
            <textarea
              dir="ltr"
              autocomplete="off"
              autocapitalize="off"
              spellcheck="false"
              aria-label={gettext("Device linking code")}
              data-link-code
              aria-describedby="link-hint"
            ></textarea>
            <button type="button" data-use-code disabled>{gettext("Continue")}</button>
            <button type="button" data-other-methods>{gettext("Other methods")}</button>
          </div>
          <div class="link-actions">
            <button
              type="button"
              class="link-primary"
              data-number-found
              data-link-step="found"
              hidden
            >{gettext("Compare numbers")}</button>
            <button
              type="button"
              data-number-decline
              data-link-step="found camera-found"
              hidden
            >{gettext("Not me")}</button>
            <button
              type="button"
              class="link-primary"
              data-number-match
              data-link-step="compare-new compare-trusted scan-review"
              hidden
            >
              <span data-link-step="scan-review" hidden>{gettext("Approve device")}</span>
              <span data-link-step="compare-new" hidden>{gettext(
                "All six digits match"
              )}</span>
              <span data-link-step="compare-trusted" hidden>{gettext(
                "Match and approve"
              )}</span>
            </button>
            <button
              type="button"
              data-number-no
              data-link-step="answering compare-new compare-trusted confirmed scan-check scan-review scan-wait"
              hidden
            >{gettext("Stop linking")}</button>
            <button
              type="button"
              class="link-primary"
              data-number-done
              data-link-step="approved"
              hidden
            >{gettext("Done")}</button>
            <button
              type="button"
              class="link-primary"
              data-number-retry
              data-link-step="stopped occupied limited"
              hidden
            >{gettext("Try again")}</button>
            <button type="button" data-number-review hidden>{gettext(
              "Review new sign-in"
            )}</button>
            <div id="link-problem">
              <.recovery>
                <:problem name="photo" icon={:photo}>
                  {gettext(
                    "Choose a clearer photo with all four corners of the QR code."
                  )}
                </:problem>
                <:problem name="no-scan" icon={:camera_off}>
                  {gettext("On the new device, tap “Compare numbers instead”.")}
                </:problem>
                <:problem name="missing" icon={:camera_off}>
                  {gettext("No camera found")}
                </:problem>
                <:problem name="camera" icon={:camera_off}>
                  {gettext("Camera unavailable")}
                </:problem>
                <:problem name="permission" icon={:camera_off}>
                  {gettext("Camera access is off")}
                </:problem>
                <:problem name="reader" icon={:qr_code}>
                  {gettext("Couldn’t scan. Try pasting the code.")}
                </:problem>
                <:problem name="request" icon={:clipboard}>
                  {gettext("Request not recognized")}
                </:problem>
                <:problem name="return" icon={:clipboard}>
                  {gettext("Approval code not recognized")}
                </:problem>
                <:problem name="invalid" icon={:shield}>
                  {gettext(
                    "We couldn’t link these devices. Check the code and your connection, then try again."
                  )}
                </:problem>
              </.recovery>
            </div>
            <button
              type="button"
              data-link-step="request response starting occupied limited stopped"
              data-show-qr
            >
              <Heroicons.qr_code class="ac-icon" />
              {gettext("Show QR code")}
            </button>
            <button
              type="button"
              class="link-primary"
              data-link-copy
              data-link-step="request response starting occupied limited stopped"
            >
              <Heroicons.document_duplicate class="ac-icon" />
              <span data-link-step="request starting occupied limited stopped">{gettext(
                "Copy request"
              )}</span>
              <span data-link-step="response">{gettext("Copy approval")}</span>
            </button>
            <button
              :if={@qr_login}
              class="link-primary"
              type="button"
              data-link-step="guide"
              data-qr-scan
            >
              <Heroicons.camera class="ac-icon" aria-hidden="true" />
              {gettext("Scan QR code")}
            </button>
            <button type="button" data-link-step="guide" data-manual-request>
              {gettext("Other methods")}
            </button>
            <button
              type="button"
              class="link-primary"
              data-link-paste
              data-link-step="approve return"
            >
              <Heroicons.clipboard class="ac-icon" />
              <span data-link-step="approve">{gettext("Paste request")}</span>
              <span data-link-step="return">{gettext("Paste approval")}</span>
            </button>
            <button
              type="button"
              class="link-primary"
              data-link-submit
              data-link-step="review"
            >
              <span data-sign>{gettext("Approve device")}</span>
              <span data-sign-copy>{gettext("Approve and copy")}</span>
            </button>
            <button type="button" data-link-step="request qr" data-have-approval>
              {gettext("Continue after approval")}
            </button>
            <button
              type="button"
              data-link-step="approve return camera-found"
              data-camera
              hidden
            >
              <Heroicons.camera class="ac-icon" />
              <span data-scan-label>{gettext("Scan QR code")}</span>
              <span data-retry-label hidden>{gettext("Try camera again")}</span>
            </button>
            <button type="button" data-link-step="approve return" data-read-qr>
              <Heroicons.photo class="ac-icon" />
              <span data-image-label>{gettext("Choose a QR image")}</span>
              <span data-image-retry hidden>{gettext("Choose another image")}</span>
            </button>
            <input type="file" accept="image/*" hidden />
            <button
              type="button"
              data-link-step="request starting occupied limited stopped"
              data-help
            >
              {gettext("Can’t use your other device?")}
            </button>
            <button type="button" data-link-step="response" data-done>{gettext(
              "Done"
            )}</button>
            <button type="button" data-link-step="help" data-resume>{gettext(
              "Back to linking"
            )}</button>
            <button type="button" data-link-step="live-qr" data-use-numbers hidden>{gettext(
              "Compare numbers instead"
            )}</button>
            <button type="button" data-link-step="live-qr" data-saved-image hidden>{gettext(
              "Use a saved image instead"
            )}</button>
            <button type="button" data-save-qr hidden>
              <Heroicons.arrow_down_tray class="ac-icon" />
              {gettext("Save QR image")}
            </button>
          </div>
          <div role="status" aria-live="polite">
            <span data-feedback="copied" hidden>{gettext("Approval copied")}</span>
            <span data-feedback="request" hidden>{gettext("Request copied")}</span>
            <span data-feedback="reading" hidden>{gettext("Reading image…")}</span>
            <span data-feedback="busy" hidden>{gettext("Checking approval…")}</span>
          </div>
        </div>
      </div>
    </dialog>
    """
  end

  attr :me, :string, required: true

  @spec personal_menu(map()) :: Phoenix.LiveView.Rendered.t()
  def personal_menu(assigns) do
    ~H"""
    <button
      id="open-profile"
      type="button"
      class="ac-icon-button"
      aria-label={gettext("My profile")}
      aria-controls="personal-menu"
      aria-haspopup="dialog"
    >
      <.monogram name={@me} />
    </button>
    <dialog
      id="personal-menu"
      class="ac-compact-dialog"
      aria-labelledby="profile-name"
      phx-mounted={JS.ignore_attributes("open")}
    >
      <form method="dialog">
        <.monogram name={@me} />
        <.typography tag="h2" id="profile-name" size="1xl" color="main">
          <bdi>{@me}</bdi>
        </.typography>
        <button type="submit" class="ac-icon-button" aria-label={gettext("Close")}>
          <Heroicons.x_mark class="ac-icon" />
        </button>
      </form>
      <button
        id="link-device"
        type="button"
        aria-haspopup="dialog"
        aria-controls="device-link"
      >
        <Heroicons.computer_desktop class="ac-icon" aria-hidden="true" />
        <.typography tag="span" size="md" color="main">
          {gettext("Sign in on another device")}
        </.typography>
        <Heroicons.chevron_right class="ac-icon" aria-hidden="true" />
      </button>
      <button type="button" phx-click="sign-out">
        <Heroicons.arrow_right_start_on_rectangle
          class="ac-icon"
          aria-hidden="true"
        />
        <.typography tag="span" size="md" color="main">
          {gettext("Sign out")}
        </.typography>
      </button>
    </dialog>
    """
  end

  attr :name, :string, required: true

  defp monogram(assigns) do
    name = String.trim(assigns.name || "")
    assigns = assign(assigns, :initial, String.first(name) || "?")

    ~H"""
    <span class="ac-monogram" aria-hidden="true">
      <.typography tag="span" size="1xs"><bdi>{@initial}</bdi></.typography>
    </span>
    """
  end

  attr :choices, :map, required: true
  attr :family_admin, :boolean, required: true
  attr :community_admin, :boolean, required: true
  attr :group_admin, :boolean, required: true
  attr :conversation_id, :string, required: true

  attr :current_path, :string, required: true
  attr :user_locale, :string, required: true

  @spec appearance_picker(map()) :: Phoenix.LiveView.Rendered.t()
  def appearance_picker(assigns) do
    assigns = assign(assigns, :styles, Appearance.styles() ++ [""])

    ~H"""
    <div
      id={"appearance-#{@conversation_id}"}
      phx-hook="Appearance"
      phx-update="ignore"
      data-choices={Jason.encode!(@choices)}
      data-inherited-styles={Jason.encode!(Appearance.inherited(@choices))}
    >
      <button
        type="button"
        class="ac-icon-button"
        aria-haspopup="dialog"
        aria-controls="appearance-picker"
        aria-label={gettext("Appearance")}
        title={gettext("Appearance")}
      >
        <Heroicons.swatch class="ac-icon" />
      </button>
      <dialog id="appearance-picker" aria-labelledby="appearance-title">
        <form class="appearance-form">
          <div class="appearance-body">
            <.typography tag="h2" id="appearance-title" size="1xl" color="main">
              {gettext("Appearance")}
            </.typography>
            <label for="appearance-scope">
              <.typography tag="span" size="1xs" color="main">
                {gettext("Change the theme for")}
              </.typography>
            </label>
            <div class="appearance-target">
              <div class="appearance-target-label" aria-hidden="true">
                <.typography tag="span" size="1xs" color="main">
                  <bdi data-scope-name></bdi>
                </.typography>
                <Heroicons.chevron_down class="ac-icon" />
              </div>
              <select id="appearance-scope" name="scope">
                <option value="local">{gettext("This chat on this device")}</option>
                <option :if={@group_admin} value="group">
                  {gettext("Everyone in this group")}
                </option>
                <option :if={@family_admin} value="family">
                  {gettext("Everyone in this family")}
                </option>
                <option :if={@community_admin} value="community">
                  {gettext("Everyone in this community")}
                </option>
              </select>
            </div>
            <div>
              <fieldset class="appearance-options">
                <legend class="sr-only">{gettext("Theme")}</legend>
                <label :for={id <- @styles} data-style={id}>
                  <input type="radio" name="style" value={id} required />
                  <.typography tag="span" size="1xs" color="main">
                    {style_name(id)}<bdi :if={id == ""} data-inherited></bdi>
                  </.typography>
                  <Heroicons.check class="appearance-check" aria-hidden="true" />
                </label>
              </fieldset>
            </div>
            <div data-shared-hint hidden>
              <.typography tag="p" size="2xs" color="deemphasized">
                {gettext("Others see changes when they reopen the chat.")}
              </.typography>
            </div>
            <label class="appearance-reader">
              <input name="plain" type="checkbox" />
              <.typography tag="span" size="1xs" color="main">
                {gettext("Always use Plain on this device")}
              </.typography>
            </label>
            <FamichatWeb.Navigation.language_switcher
              current_path={@current_path}
              user_locale={@user_locale}
              native_names
            />
            <div
              role="alert"
              hidden
              data-failed={gettext("Couldn’t save this theme. Try again.")}
              data-partial={
                gettext("Theme saved. This device couldn’t save the Plain setting.")
              }
            >
              <.typography tag="p" size="1xs" color="main">
                <span data-feedback></span>
              </.typography>
            </div>
          </div>
          <div class="appearance-actions">
            <button type="button" data-cancel>
              <.typography tag="span" size="1xs" color="main">
                {gettext("Cancel")}
              </.typography>
            </button>
            <button type="submit">
              <.typography tag="span" size="1xs" color="callout">
                {gettext("Apply")}
              </.typography>
            </button>
          </div>
        </form>
      </dialog>
    </div>
    """
  end

  defp style_name("meadow"), do: gettext("Meadow")
  defp style_name("cutout"), do: gettext("Cutout")
  defp style_name("homelab"), do: gettext("Homelab")
  defp style_name("plain"), do: gettext("Plain")
  defp style_name(""), do: gettext("Inherit")

  @doc """
  One message: the sender's name (optional), the bubble, and a status line.

  The inner block is the text of the message. The `meta` slot is the line
  below the bubble (the time, or "Sending…").

  Other code reads this markup, so keep these parts:

    * `[data-role=message]` with `data-send-state` and `data-client-id`
    * `data-side` names incoming, outgoing and system rows
    * `[data-message-body]` holds the message text and nothing else
    * the message text is the only `<p>`

  The readers are the outbox hook (`message_channel_hook.js`), the browser
  check (`verification/reliable-send/browser/driver.js`) and
  `home_live_send_test.exs`.
  """
  attr :side, :string, required: true, values: ~w(incoming outgoing system)
  attr :state, :string, default: "sent", values: ~w(sent pending failed)
  attr :client_id, :string, default: nil
  attr :sender, :string, default: nil
  slot :inner_block, required: true
  slot :meta

  def message(assigns) do
    ~H"""
    <div
      data-role="message"
      data-side={@side}
      data-send-state={@state}
      data-client-id={@client_id}
      class={["ac-chat-message", row_class(@side)]}
    >
      <div :if={@sender} class="ac-speaker">
        <.monogram name={@sender} />
        <.typography
          tag="span"
          size="2xs"
          color="deemphasized"
          class="ac-chat-sender"
        >
          <bdi>{@sender}</bdi>
        </.typography>
      </div>
      <div
        data-message-body
        class={["ac-chat-bubble", "ac-chat-bubble-#{@side}"]}
      >
        <.typography
          tag="p"
          size={if @side == "system", do: "2xs", else: "md"}
          color={text_color(@side)}
        >
          {render_slot(@inner_block)}
        </.typography>
      </div>
      <div class="ac-chat-meta">{render_slot(@meta)}</div>
    </div>
    """
  end

  defp row_class("outgoing"), do: "self-end items-end"
  defp row_class("incoming"), do: "self-start items-start"
  defp row_class("system"), do: "self-center items-center"

  defp text_color("outgoing"), do: "callout"
  defp text_color("incoming"), do: "main"
  defp text_color("system"), do: "deemphasized"

  @doc """
  The date line above the first message of a day: "Today", "Yesterday", or
  the date. `time` is the time of that message in the reader's time zone.
  """
  attr :time, DateTime, required: true

  def day_line(assigns) do
    ~H"""
    <.typography tag="span" size="2xs" color="deemphasized" class="ac-chat-day">
      <time datetime={Date.to_iso8601(DateTime.to_date(@time))}>
        {day_label(@time)}
      </time>
    </.typography>
    """
  end

  @doc false
  @spec day_label(DateTime.t(), DateTime.t() | nil) :: String.t()
  def day_label(%DateTime{} = time, now \\ nil) do
    day = DateTime.to_date(time)
    now = now || DateTime.now!(time.time_zone, Tzdata.TimeZoneDatabase)
    today = DateTime.to_date(now)

    cond do
      day == today ->
        gettext("Today")

      day == Date.add(today, -1) ->
        gettext("Yesterday")

      day.year == today.year ->
        # A strftime format for a date in this year, for example "Nov 28".
        Calendar.strftime(day, gettext("%b %-d"))

      true ->
        # A strftime format for a date in another year, for example
        # "Nov 28, 2025".
        Calendar.strftime(day, gettext("%b %-d, %Y"))
    end
  end

  @doc """
  A line of text in a box, for something the person must know (an error, a
  removed device).
  """
  attr :id, :string, default: nil
  attr :kind, :string, default: "error", values: ~w(error warning)
  slot :inner_block, required: true

  def notice(assigns) do
    ~H"""
    <div id={@id} role="alert" class={["ac-notice", "ac-notice-#{@kind}"]}>
      {render_slot(@inner_block)}
    </div>
    """
  end

  attr :invite_url, :string, required: true

  @spec family_invite(map()) :: Phoenix.LiveView.Rendered.t()
  def family_invite(assigns) do
    ~H"""
    <.pill_button phx-click="generate_invite">
      {gettext("Invite a family member")}
    </.pill_button>

    <%= if @invite_url do %>
      <div class="ac-family-invite">
        <.typography tag="p" size="1xs" color="deemphasized">
          {gettext(
            "Send this link to the person you want to invite. It expires in 72 hours and can only be used once."
          )}
        </.typography>
        <div class="ac-family-invite-controls">
          <input
            type="text"
            readonly
            class="ac-text-input"
            value={@invite_url}
            id="invite-url-display"
            aria-label={gettext("Invite link")}
          />
          <.pill_button
            phx-hook="CopyToClipboard"
            id="copy-invite-url"
            data-copy-value={@invite_url}
          >
            {gettext("Copy")}
          </.pill_button>
        </div>
      </div>
    <% end %>
    """
  end

  @doc """
  A rounded button with a text label. With `href` it is a link.

  `kind` is the weight of the action: `primary` (the one main action),
  `secondary`, or `plain` (text only).
  """
  attr :kind, :string, default: "primary", values: ~w(primary secondary plain)
  attr :size, :string, default: "md", values: ~w(md 1xs 2xs)
  attr :href, :string, default: nil
  attr :class, :string, default: nil

  attr :rest, :global, include: ~w(type name value disabled)

  slot :inner_block, required: true

  def pill_button(%{href: href} = assigns) when is_binary(href) do
    ~H"""
    <a href={@href} class={pill_class(@kind, @class)} {@rest}>
      <.pill_label kind={@kind} size={@size}>
        {render_slot(@inner_block)}
      </.pill_label>
    </a>
    """
  end

  def pill_button(assigns) do
    ~H"""
    <button class={pill_class(@kind, @class)} {@rest}>
      <.pill_label kind={@kind} size={@size}>
        {render_slot(@inner_block)}
      </.pill_label>
    </button>
    """
  end

  attr :kind, :string, required: true
  attr :size, :string, required: true
  slot :inner_block, required: true

  defp pill_label(assigns) do
    ~H"""
    <.typography
      tag="span"
      size={@size}
      color={if @kind == "primary", do: "callout", else: "deemphasized"}
    >
      {render_slot(@inner_block)}
    </.typography>
    """
  end

  defp pill_class("primary", extra),
    do: ["ac-primary-button rounded-full px-md py-2xs", extra]

  defp pill_class("secondary", extra),
    do: ["ac-secondary-button rounded-full px-md py-2xs", extra]

  defp pill_class("plain", extra), do: ["rounded-full px-md py-2xs", extra]
end
