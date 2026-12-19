defmodule FamichatWeb.Preferences do
  @moduledoc """
  Shared settings controls. The native input owns selection and focus.
  The caller owns the value, its lifetime and the audience for a change.
  """
  use Phoenix.Component
  use Gettext, backend: FamichatWeb.Gettext
  import FamichatWeb.Components.Typography

  alias Famichat.Chat.Appearance

  attr :title, :string, required: true
  attr :heading_id, :string, required: true
  slot :action
  slot :inner_block, required: true

  @spec panel(map()) :: Phoenix.LiveView.Rendered.t()
  def panel(assigns) do
    ~H"""
    <section class="pref-panel" aria-labelledby={@heading_id}>
      <div class="pref-heading">
        <.typography tag="h2" id={@heading_id} size="1xl" color="main">
          {@title}
        </.typography>
        {render_slot(@action)}
      </div>
      {render_slot(@inner_block)}
    </section>
    """
  end

  attr :label, :string, required: true
  attr :detail, :string, default: nil
  slot :leading
  slot :trailing

  @spec row(map()) :: Phoenix.LiveView.Rendered.t()
  def row(assigns) do
    ~H"""
    <span class="pref-row">
      {render_slot(@leading)}
      <span class="pref-copy">
        <.typography tag="span" class="pref-label" size="1xs" color="main">
          {@label}
        </.typography>
        <.typography
          :if={@detail}
          class="pref-detail"
          tag="span"
          size="2xs"
          color="deemphasized"
        >
          {@detail}
        </.typography>
      </span>
      {render_slot(@trailing)}
    </span>
    """
  end

  attr :name, :string, required: true
  attr :kind, :atom, values: [:switch, :checkbox, :radio], default: :radio
  attr :disabled, :boolean, default: false
  attr :value, :string, default: nil
  attr :checked, :boolean, default: false
  attr :label, :string, required: true
  attr :detail, :string, default: nil
  slot :leading

  @spec choice(map()) :: Phoenix.LiveView.Rendered.t()
  def choice(assigns) do
    ~H"""
    <label class="pref-choice">
      <input
        type={if @kind == :radio, do: "radio", else: "checkbox"}
        role={if @kind == :switch, do: "switch"}
        disabled={@disabled}
        name={@name}
        value={@value}
        checked={@checked}
      />
      <.row label={@label} detail={@detail}>
        <:leading>{render_slot(@leading)}</:leading>
        <:trailing>
          <Heroicons.check
            :if={@kind == :radio}
            class="ac-icon pref-check"
            aria-hidden="true"
          />
          <span :if={@kind == :switch} class="pref-switch" aria-hidden="true"></span>
          <span :if={@kind == :checkbox} class="pref-box" aria-hidden="true">
            <Heroicons.check class="pref-mark" />
          </span>
        </:trailing>
      </.row>
    </label>
    """
  end

  attr :label, :string, required: true
  attr :name, :string, required: true
  attr :options, :list, required: true
  attr :value, :string, required: true
  attr :disabled, :boolean, default: false

  @spec select(map()) :: Phoenix.LiveView.Rendered.t()
  def select(assigns) do
    ~H"""
    <label class="pref-select">
      <.typography tag="span" size="1xs" color="main">{@label}</.typography>
      <span class="pref-field">
        <select name={@name} disabled={@disabled}>
          <option :for={{id, text} <- @options} value={id} selected={id == @value}>
            {text}
          </option>
        </select>
        <Heroicons.chevron_down class="pref-arrow" aria-hidden="true" />
      </span>
    </label>
    """
  end

  attr :selected, :string, default: ""
  attr :parent, :string, required: true
  attr :source, :string, required: true

  @spec theme_choices(map()) :: Phoenix.LiveView.Rendered.t()
  def theme_choices(assigns) do
    ~H"""
    <fieldset class="pref-group appearance-options">
      <legend class="sr-only">{gettext("Theme")}</legend>
      <.choice
        name="style"
        value=""
        label={@source}
        detail={style_name(@parent)}
        checked={@selected == ""}
      >
        <:leading>
          <span class="pref-source"><Heroicons.user_group
            class="ac-icon"
            aria-hidden="true"
          /></span>
        </:leading>
      </.choice>
      <.choice
        :for={id <- Appearance.styles()}
        name="style"
        value={id}
        checked={@selected == id}
        label={style_name(id)}
      >
        <:leading>
          <span class="pref-swatch" data-style={id} aria-hidden="true"></span>
        </:leading>
      </.choice>
    </fieldset>
    """
  end

  @spec plain_switch(map()) :: Phoenix.LiveView.Rendered.t()
  def plain_switch(assigns) do
    ~H"""
    <.choice
      kind={:switch}
      name="plain"
      label={gettext("Always use Plain")}
      detail={gettext("All chats in this browser")}
    />
    """
  end

  @spec style_name(String.t()) :: String.t()
  def style_name("meadow"), do: gettext("Meadow")
  def style_name("cutout"), do: gettext("Cutout")
  def style_name("homelab"), do: gettext("Homelab")
  def style_name("plain"), do: gettext("Plain")
end
