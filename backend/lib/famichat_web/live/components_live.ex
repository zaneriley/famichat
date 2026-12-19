defmodule FamichatWeb.ComponentsLive do
  @moduledoc """
  Development workbench. All specimens are local native controls with
  separate form owners. No chat hooks, user data or preference writes.
  """
  use Phoenix.LiveView
  use Gettext, backend: FamichatWeb.Gettext
  import FamichatWeb.Components.Typography

  alias Famichat.Chat.Appearance
  alias FamichatWeb.Preferences

  @impl true
  @spec mount(map(), map(), Phoenix.LiveView.Socket.t()) ::
          {:ok, Phoenix.LiveView.Socket.t()}
  def mount(_params, _session, socket) do
    {:ok, assign(socket, :styles, Appearance.styles())}
  end

  @impl true
  @spec render(map()) :: Phoenix.LiveView.Rendered.t()
  def render(assigns) do
    ~H"""
    <div class="lab-controls">
      <.picker
        name="theme"
        label={gettext("Theme")}
        options={
          [{"all", gettext("All themes")}] ++
            Enum.map(@styles, &{&1, Preferences.style_name(&1)})
        }
      />
      <.picker
        name="scheme"
        label={gettext("Display")}
        options={[
          {"auto", gettext("System")},
          {"light", gettext("Light")},
          {"dark", gettext("Dark")}
        ]}
      />
      <.picker
        name="width"
        label={gettext("Width")}
        options={[
          {"fit", gettext("Fit")},
          {"small", "320"},
          {"medium", "390"},
          {"large", "480"}
        ]}
      />
      <.picker
        name="direction"
        label={gettext("Direction")}
        options={[
          {"ltr", gettext("Left to right")},
          {"rtl", gettext("Right to left")}
        ]}
      />
      <.picker
        name="length"
        label={gettext("Labels")}
        options={[
          {"normal", gettext("Standard")},
          {"short", gettext("Short")},
          {"long", gettext("Long")}
        ]}
      />
      <.picker
        name="motion"
        label={gettext("Motion")}
        options={[{"realtime", "1×"}, {"slow", "0.25×"}]}
      />
    </div>
    <div class="lab-grid">
      <form
        :for={style <- @styles}
        :key={style}
        id={"sample-#{style}"}
        phx-hook="DownloadExample"
        class="pref-sample"
        data-appearance={style}
      >
        <.typography tag="h2" size="md" color="main">
          {Preferences.style_name(style)}
        </.typography>
        <Preferences.panel
          title={gettext("Media downloads")}
          heading_id={"downloads-#{style}"}
        >
          <div class="pref-group">
            <Preferences.choice
              kind={:switch}
              name="wifi"
              label={gettext("Wi-Fi")}
              checked
            />
            <Preferences.choice
              kind={:switch}
              name="mobile"
              label={gettext("Mobile data")}
            />
            <Preferences.choice
              kind={:switch}
              name="roaming"
              label={gettext("Roaming")}
              disabled
            />
          </div>
          <fieldset class="pref-group" name="media">
            <legend class="sr-only">{gettext("Media downloads")}</legend>
            <Preferences.choice
              kind={:checkbox}
              name="all"
              label={gettext("Select all")}
            />
            <Preferences.choice
              kind={:checkbox}
              name="photos"
              label={gettext("Photos")}
              checked
            />
            <Preferences.choice
              kind={:checkbox}
              name="videos"
              label={gettext("Videos")}
            />
            <Preferences.choice
              kind={:checkbox}
              name="files"
              label={gettext("Files")}
            />
          </fieldset>
          <Preferences.select
            name="quality"
            label={gettext("Photo quality")}
            value="standard"
            options={[
              {"compact", gettext("Compact")},
              {"standard", gettext("Standard")},
              {"original", gettext("Original")}
            ]}
          />
        </Preferences.panel>
        <Preferences.panel
          title={gettext("Chat theme")}
          heading_id={"theme-#{style}"}
        >
          <Preferences.theme_choices
            selected={style}
            parent="cutout"
            source={gettext("Family default")}
          />
        </Preferences.panel>
        <Preferences.panel
          title={gettext("Notifications")}
          heading_id={"notifications-#{style}"}
        >
          <fieldset class="pref-group">
            <legend class="sr-only">{gettext("Notifications")}</legend>
            <Preferences.choice
              name="notify"
              value="all"
              label={gettext("All messages")}
            />
            <Preferences.choice
              name="notify"
              value="mentions"
              label={gettext("Mentions only")}
              checked
            />
            <Preferences.choice name="notify" value="off" label={gettext("Off")} />
          </fieldset>
          <Preferences.choice
            kind={:switch}
            name="preview"
            label={gettext("Show previews")}
            checked
          />
        </Preferences.panel>
        <Preferences.panel
          title={gettext("Profile")}
          heading_id={"profile-#{style}"}
        >
          <div class="pref-group">
            <div
              :for={
                {size, label} <- [
                  {"short", gettext("Devices")},
                  {"normal", gettext("Sign in on another device")},
                  {"long",
                   gettext("Sign in on another device with a QR code or passkey")}
                ]
              }
              data-length={size}
            >
              <Preferences.row label={label}>
                <:leading>
                  <Heroicons.computer_desktop class="ac-icon" aria-hidden="true" />
                </:leading>
                <:trailing>
                  <Heroicons.chevron_right class="ac-icon" aria-hidden="true" />
                </:trailing>
              </Preferences.row>
            </div>
            <Preferences.plain_switch />
          </div>
          <button type="reset" class="pref-primary">
            <.typography tag="span" size="1xs" color="callout">
              {gettext("Reset")}
            </.typography>
          </button>
        </Preferences.panel>
      </form>
    </div>
    """
  end

  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :options, :list, required: true

  defp picker(assigns) do
    ~H"""
    <label>
      <.typography tag="span" size="2xs" color="deemphasized">{@label}</.typography>
      <select name={@name}>
        <option :for={{value, text} <- @options} value={value}>{text}</option>
      </select>
    </label>
    """
  end
end
