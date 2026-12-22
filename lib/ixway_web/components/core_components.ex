defmodule IxwayWeb.CoreComponents do
  @moduledoc """
  Provides core UI components.

  At first glance, this module may seem daunting, but its goal is to provide
  core building blocks for your application, such as tables, forms, and
  inputs. The components consist mostly of markup and are well-documented
  with doc strings and declarative assigns. You may customize and style
  them in any way you want, based on your application growth and needs.

  The foundation for styling is Tailwind CSS, a utility-first CSS framework,
  augmented with daisyUI, a Tailwind CSS plugin that provides UI components
  and themes. Here are useful references:

    * [daisyUI](https://daisyui.com/docs/intro/) - a good place to get
      started and see the available components.

    * [Tailwind CSS](https://tailwindcss.com) - the foundational framework
      we build on. You will use it for layout, sizing, flexbox, grid, and
      spacing.

    * [Heroicons](https://heroicons.com) - see `icon/1` for usage.

    * [Phoenix.Component](https://phoenix-live-view.hexdocs.pm/Phoenix.Component.html) -
      the component system used by Phoenix. Some components, such as `<.link>`
      and `<.form>`, are defined there.

  """
  use Phoenix.Component
  use Gettext, backend: IxwayWeb.Gettext

  alias Phoenix.HTML.Form
  alias Phoenix.LiveView.JS

  @doc """
  Renders flash notices.

  ## Examples

      <.flash kind={:info} flash={@flash} />
      <.flash
        id="welcome-back"
        kind={:info}
        phx-mounted={show("#welcome-back") |> JS.remove_attribute("hidden")}
        hidden
      >
        Welcome Back!
      </.flash>
  """
  attr :id, :string, doc: "the optional id of flash container"
  attr :flash, :map, default: %{}, doc: "the map of flash messages to display"
  attr :title, :string, default: nil
  attr :stacked, :boolean, default: false
  attr :kind, :atom, values: [:info, :error], doc: "used for styling and flash lookup"
  attr :rest, :global, doc: "the arbitrary HTML attributes to add to the flash container"

  slot :inner_block, doc: "the optional inner block that renders the flash message"

  @spec flash(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def flash(assigns) do
    assigns = assign_new(assigns, :id, fn -> "flash-#{assigns.kind}" end)

    ~H"""
    <ix-toast
      :if={msg = render_slot(@inner_block) || Phoenix.Flash.get(@flash, @kind)}
      id={@id}
      data-toast-message={Phoenix.Flash.get(@flash, @kind)}
      phx-click={JS.push("lv:clear-flash", value: %{key: @kind})}
      role={if @kind == :error, do: "alert", else: "status"}
      class={!@stacked && "toast toast-bottom toast-end z-50"}
      {@rest}
    >
      <%!-- The glyph is the class's `::before`; the title carries the word. --%>
      <div class={[
        "ix-flash max-w-[calc(100vw-2rem)] text-wrap",
        @kind == :info && "ix-flash-info",
        @kind == :error && "ix-flash-error"
      ]}>
        <div class="min-w-0">
          <p :if={@title} class="ix-flash-title">{@title}</p>
          <p class={if @title, do: "ix-flash-msg", else: "text-sm"}>{msg}</p>
        </div>
        <button type="button" class="ix-flash-close" data-toast-dismiss aria-label={gettext("close")}>
          <.icon name="hero-x-mark" class="size-4" />
        </button>
      </div>
    </ix-toast>
    """
  end

  @doc """
  The AGPL-3.0 §13 **Source** link: where a user of this installation gets the
  source it runs (`Ixway.SourceCode.url/0`). Every browser page renders one,
  sign-in and error pages included, so it must depend on nothing but the
  environment: no assigns, scope or database.
  """
  attr :id, :string, default: "source-link"
  attr :class, :any, default: nil

  @spec source_link(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def source_link(assigns) do
    ~H"""
    <a
      id={@id}
      href={Ixway.SourceCode.url()}
      target="_blank"
      rel="noopener noreferrer"
      class={["text-xs text-muted hover:underline focus-visible:underline", @class]}
      aria-label="Source code of this installation (opens in a new tab)"
    >
      Source
    </a>
    """
  end

  @doc """
  Renders a button with navigation support.

  ## Examples

      <.button>Send!</.button>
      <.button phx-click="go" variant="primary">Send!</.button>
      <.button navigate={~p"/"}>Home</.button>
  """
  attr :rest, :global, include: ~w(href navigate patch method download name value disabled type)
  attr :class, :any
  attr :variant, :string, values: ~w(primary ghost danger)
  slot :inner_block, required: true

  @spec button(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def button(%{rest: rest} = assigns) do
    variants = %{
      "primary" => "btn-primary",
      "ghost" => "btn-ghost",
      "danger" => "btn-error btn-outline",
      nil => "btn-primary btn-soft"
    }

    assigns =
      assign_new(assigns, :class, fn ->
        ["btn", Map.fetch!(variants, assigns[:variant])]
      end)

    if rest[:href] || rest[:navigate] || rest[:patch] do
      ~H"""
      <.link class={@class} {@rest}>
        {render_slot(@inner_block)}
      </.link>
      """
    else
      ~H"""
      <button class={@class} {@rest}>
        {render_slot(@inner_block)}
      </button>
      """
    end
  end

  @doc """
  Renders an input with label and error messages.

  A `Phoenix.HTML.FormField` may be passed as argument,
  which is used to retrieve the input name, id, and values.
  Otherwise all attributes may be passed explicitly.

  ## Types

  This function accepts all HTML input types, considering that:

    * You may also set `type="select"` to render a `<.native_picker>` tag

    * `type="checkbox"` is used exclusively to render boolean values

    * For live file uploads, see `Phoenix.Component.live_file_input/1`

  See https://developer.mozilla.org/en-US/docs/Web/HTML/Element/input
  for more information. Unsupported types, such as radio, are best
  written directly in your templates.

  ## Examples

  ```heex
  <.input field={@form[:email]} type="email" />
  <.input name="my-input" errors={["oh no!"]} />
  ```

  ## Select type

  When using `type="select"`, you must pass the `options` and optionally
  a `value` to mark which option should be preselected.

  ```heex
  <.input field={@form[:user_type]} type="select" options={["Admin": "admin", "User": "user"]} />
  ```

  For more information on what kind of data can be passed to `options` see
  [`options_for_select`](https://phoenix-html.hexdocs.pm/Phoenix.HTML.Form.html#options_for_select/2).
  """
  attr :id, :any, default: nil
  attr :name, :any
  attr :label, :string, default: nil
  attr :value, :any

  attr :type, :string,
    default: "text",
    values: ~w(checkbox color date datetime-local email file month number password
               search select tel text textarea time url week hidden)

  attr :field, Phoenix.HTML.FormField,
    doc: "a form field struct retrieved from the form, for example: @form[:email]"

  attr :errors, :list, default: []
  attr :checked, :boolean, doc: "the checked flag for checkbox inputs"
  attr :prompt, :string, default: nil, doc: "the prompt for select inputs"
  attr :options, :list, doc: "the options to pass to Phoenix.HTML.Form.options_for_select/2"
  attr :multiple, :boolean, default: false, doc: "the multiple flag for select inputs"
  attr :class, :any, default: nil, doc: "the input class to use over defaults"
  attr :error_class, :any, default: nil, doc: "the input error class to use over defaults"

  attr :rest, :global,
    include: ~w(accept autocomplete capture cols disabled form list max maxlength min minlength
                multiple pattern placeholder readonly required rows size step)

  @spec input(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def input(%{field: %Phoenix.HTML.FormField{} = field} = assigns) do
    errors = if Phoenix.Component.used_input?(field), do: field.errors, else: []

    assigns
    |> assign(field: nil, id: assigns.id || field.id)
    |> assign(:errors, Enum.map(errors, &translate_error(&1)))
    |> assign_new(:name, fn -> if assigns.multiple, do: field.name <> "[]", else: field.name end)
    |> assign_new(:value, fn -> field.value end)
    |> input()
  end

  def input(%{type: "hidden"} = assigns) do
    ~H"""
    <input type="hidden" id={@id} name={@name} value={@value} {@rest} />
    """
  end

  def input(%{errors: []} = assigns), do: assigns |> assign(:error_id, nil) |> input_control()

  def input(assigns) do
    error_id = assigns.id && "#{assigns.id}-errors"
    rest = Map.put(assigns.rest, :"aria-invalid", "true")

    rest =
      if error_id do
        description = Enum.join(List.wrap(rest[:"aria-describedby"]) ++ [error_id], " ")
        Map.put(rest, :"aria-describedby", description)
      else
        rest
      end

    assigns |> assign(error_id: error_id, rest: rest) |> input_control()
  end

  defp input_control(%{type: "checkbox"} = assigns) do
    assigns =
      assign_new(assigns, :checked, fn ->
        Form.normalize_value("checkbox", assigns[:value])
      end)

    ~H"""
    <div class="fieldset ix-field mb-2">
      <label for={@id}>
        <input
          type="hidden"
          name={@name}
          value="false"
          disabled={@rest[:disabled]}
          form={@rest[:form]}
        />
        <span class="label">
          <input
            type="checkbox"
            id={@id}
            name={@name}
            value="true"
            checked={@checked}
            class={@class || "checkbox checkbox-sm"}
            {@rest}
          />{@label}
        </span>
      </label>
      <.input_errors id={@error_id} errors={@errors} />
    </div>
    """
  end

  defp input_control(%{type: "select"} = assigns) do
    ~H"""
    <div class="fieldset ix-field mb-2">
      <label for={@id}>
        <span :if={@label} class="label ix-label mb-1">{@label}</span>
        <.native_picker
          id={@id}
          name={@name}
          class={[@class || "w-full select", @errors != [] && (@error_class || "select-error")]}
          multiple={@multiple}
          {@rest}
        >
          <option :if={@prompt} value="">{@prompt}</option>
          {Phoenix.HTML.Form.options_for_select(@options, @value)}
        </.native_picker>
      </label>
      <.input_errors id={@error_id} errors={@errors} />
    </div>
    """
  end

  defp input_control(%{type: "textarea"} = assigns) do
    ~H"""
    <div class="fieldset ix-field mb-2">
      <label for={@id}>
        <span :if={@label} class="label ix-label mb-1">{@label}</span>
        <textarea
          id={@id}
          name={@name}
          class={[
            @class || "w-full textarea",
            @errors != [] && (@error_class || "textarea-error")
          ]}
          {@rest}
        >{Phoenix.HTML.Form.normalize_value("textarea", @value)}</textarea>
      </label>
      <.input_errors id={@error_id} errors={@errors} />
    </div>
    """
  end

  defp input_control(%{type: type} = assigns)
       when type in ~w(date datetime-local month week time) do
    ~H"""
    <div class="fieldset ix-field mb-2">
      <label :if={@label} id={@id <> "-label"} class="label ix-label mb-1">{@label}</label>
      <.calendar_input
        id={@id}
        name={@name}
        value={@value}
        type={@type}
        label={@label}
        {@rest}
      />
      <.input_errors id={@error_id} errors={@errors} />
    </div>
    """
  end

  # All other inputs, such as text, URL and password, are handled here.
  defp input_control(assigns) do
    ~H"""
    <div class="fieldset ix-field mb-2">
      <label for={@id}>
        <span :if={@label} class="label ix-label mb-1">{@label}</span>
        <input
          type={@type}
          name={@name}
          id={@id}
          value={Phoenix.HTML.Form.normalize_value(@type, @value)}
          class={[
            @class || ["w-full input", @type == "url" && "font-mono"],
            @errors != [] && (@error_class || "input-error")
          ]}
          {@rest}
        />
      </label>
      <.input_errors id={@error_id} errors={@errors} />
    </div>
    """
  end

  @doc """
  A native select enhanced by Erabi. The native field remains server-owned,
  including dynamic options, validation and form events. Only the sibling
  mount belongs to the picker engine; before JavaScript it is a normal select.
  """
  attr :id, :any, default: nil
  attr :name, :any, default: nil
  attr :class, :any, default: "select"
  attr :multiple, :boolean, default: false
  attr :rest, :global, include: ~w(autofocus disabled form required size autocomplete value)
  slot :inner_block, required: true

  @spec native_picker(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def native_picker(assigns) do
    id =
      assigns.id || "picker-" <> String.replace(to_string(assigns.name), ~r/[^a-zA-Z0-9_-]/, "-")

    assigns = assign(assigns, id: id, wrapper_class: picker_classes(assigns.class))

    ~H"""
    <span id={@id <> "-picker"} phx-hook="IxwayPicker" class={["ix-native-picker", @wrapper_class]}>
      <select id={@id} name={@name} multiple={@multiple} class={@class} {@rest}>
        {render_slot(@inner_block)}
      </select>
      <span id={@id <> "-picker-control"} data-picker-control phx-update="ignore" hidden></span>
    </span>
    """
  end

  defp picker_classes(classes) do
    classes
    |> List.wrap()
    |> List.flatten()
    |> Enum.reject(&(&1 in [nil, false]))
    |> Enum.join(" ")
    |> String.split()
    |> Enum.reject(&(String.starts_with?(&1, ["select", "input"]) or &1 == "cursor-pointer"))
  end

  @doc "A Koyomi form input; datetime bounds remain instants in UTC."
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :any, default: nil
  attr :type, :string, default: "date"
  attr :label, :string, default: nil
  attr :class, :any, default: nil
  attr :rest, :global, include: ~w(min max required disabled form)

  @spec calendar_input(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def calendar_input(assigns) do
    assigns =
      assigns
      |> assign(:rest, calendar_bounds(assigns.rest, assigns.type))
      |> assign(:value, calendar_value(assigns.value, assigns.type))

    ~H"""
    <Koyomi.Components.date_picker
      :if={@type == "date"}
      id={@id}
      name={@name}
      value={@value}
      label={@label}
      class={picker_classes(@class)}
      time_zone="Etc/UTC"
      {@rest}
    />
    <Koyomi.Components.datetime_picker
      :if={@type == "datetime-local"}
      id={@id}
      name={@name}
      value={@value}
      label={@label}
      class={picker_classes(@class)}
      time_zone="Etc/UTC"
      {@rest}
    />
    <Koyomi.Components.month_picker
      :if={@type == "month"}
      id={@id}
      name={@name}
      value={@value}
      label={@label}
      class={picker_classes(@class)}
      time_zone="Etc/UTC"
      {@rest}
    />
    <Koyomi.Components.week_picker
      :if={@type == "week"}
      id={@id}
      name={@name}
      value={@value}
      label={@label}
      class={picker_classes(@class)}
      time_zone="Etc/UTC"
      {@rest}
    />
    <Koyomi.Components.time_picker
      :if={@type == "time"}
      id={@id}
      name={@name}
      value={@value}
      label={@label}
      class={picker_classes(@class)}
      time_zone="Etc/UTC"
      {@rest}
    />
    """
  end

  defp calendar_value(value, "datetime-local") when is_binary(value) and value != "" do
    case DateTime.from_iso8601(value) do
      {:ok, at, _} ->
        at

      _ ->
        case NaiveDateTime.from_iso8601(with_seconds(value)) do
          {:ok, at} -> DateTime.from_naive!(at, "Etc/UTC")
          _ -> value
        end
    end
  end

  defp calendar_value(value, _type), do: value

  defp calendar_bounds(rest, "time") do
    {bounds, rest} = Map.split(rest, [:min, :max])

    rules =
      Enum.map(bounds, fn {key, value} ->
        time = if is_binary(value), do: Time.from_iso8601!(with_seconds(value)), else: value
        {if(key == :min, do: :min_time, else: :max_time), time}
      end)

    if rules == [], do: rest, else: Map.put(rest, :rules, rules)
  end

  defp calendar_bounds(rest, type) do
    Map.new(rest, fn
      {key, value} when key in [:min, :max] and is_binary(value) and value != "" ->
        {key, calendar_bound(value, type)}

      pair ->
        pair
    end)
  end

  defp calendar_bound(value, "datetime-local") do
    case DateTime.from_iso8601(value) do
      {:ok, at, _} ->
        at

      _ ->
        value
        |> with_seconds()
        |> NaiveDateTime.from_iso8601!()
        |> DateTime.from_naive!("Etc/UTC")
    end
  end

  defp calendar_bound(value, "month") when byte_size(value) == 7,
    do: Date.from_iso8601!(value <> "-01")

  defp calendar_bound(value, _type), do: Date.from_iso8601!(value)
  defp with_seconds(value) when byte_size(value) in [5, 16], do: value <> ":00"
  defp with_seconds(value), do: value

  defp input_errors(assigns) do
    ~H"""
    <p :if={@errors != []} id={@id} class="mt-1.5 space-y-1.5 text-error">
      <span :for={msg <- @errors} class="ix-error">{msg}</span>
    </p>
    """
  end

  @doc """
  Renders a header with title.
  """
  slot :inner_block, required: true
  slot :subtitle
  slot :actions

  @spec header(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def header(assigns) do
    ~H"""
    <header class={[@actions != [] && "flex items-center justify-between gap-6", "pb-4"]}>
      <div>
        <h1 class="text-lg font-semibold leading-8">
          {render_slot(@inner_block)}
        </h1>
        <p :if={@subtitle != []} class="text-sm text-base-content/70">
          {render_slot(@subtitle)}
        </p>
      </div>
      <div class="flex-none">{render_slot(@actions)}</div>
    </header>
    """
  end

  @doc """
  Renders a data list.

  ## Examples

      <.list>
        <:item title="Title">{@post.title}</:item>
        <:item title="Views">{@post.views}</:item>
      </.list>
  """
  slot :item, required: true do
    attr :title, :string, required: true
  end

  @spec list(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def list(assigns) do
    ~H"""
    <ul class="list">
      <li :for={item <- @item} class="list-row">
        <div class="list-col-grow">
          <div class="font-bold">{item.title}</div>
          <div>{render_slot(item)}</div>
        </div>
      </li>
    </ul>
    """
  end

  @doc """
  Renders a [Heroicon](https://heroicons.com).

  Heroicons come in three styles – outline, solid, and mini.
  By default, the outline style is used, but solid and mini may
  be applied by using the `-solid` and `-mini` suffix.

  You can customize the size and colors of the icons by setting
  width, height, and background color classes.

  Icons are extracted from the `deps/heroicons` directory and bundled within
  your compiled app.css by the plugin in `assets/vendor/heroicons.js`.

  ## Examples

      <.icon name="hero-x-mark" />
      <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
  """
  attr :name, :string, required: true
  attr :class, :any, default: "size-4"

  @spec icon(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def icon(%{name: "hero-" <> _} = assigns) do
    ~H"""
    <span class={[@name, @class]} />
    """
  end

  ## JS Commands

  @typedoc "A sequence of LiveView commands that can be extended with a transition."
  @type js_command :: %JS{}

  @doc "Appends the opening transition for elements matching the selector."
  @spec show(js :: js_command(), selector :: String.t()) :: js_command()
  def show(js \\ %JS{}, selector) do
    JS.show(js,
      to: selector,
      time: 300,
      transition:
        {"transition-all ease-out duration-300",
         "opacity-0 translate-y-4 sm:translate-y-0 sm:scale-95",
         "opacity-100 translate-y-0 sm:scale-100"}
    )
  end

  @doc "Appends the closing transition for elements matching the selector."
  @spec hide(js :: js_command(), selector :: String.t()) :: js_command()
  def hide(js \\ %JS{}, selector) do
    JS.hide(js,
      to: selector,
      time: 200,
      transition:
        {"transition-all ease-in duration-200", "opacity-100 translate-y-0 sm:scale-100",
         "opacity-0 translate-y-4 sm:translate-y-0 sm:scale-95"}
    )
  end

  @doc """
  Translates an error message using gettext.
  """
  @spec translate_error(error :: {String.t(), keyword()}) :: String.t()
  def translate_error({msg, opts}) do
    # When using gettext, we typically pass the strings we want
    # to translate as a static argument:
    #
    #     # Translate the number of files with plural rules
    #     dngettext("errors", "1 file", "%{count} files", count)
    #
    # However the error messages in our forms and APIs are generated
    # dynamically, so we need to translate them by calling Gettext
    # with our gettext backend as first argument. Translations are
    # available in the errors.po file (as we use the "errors" domain).
    if count = opts[:count] do
      Gettext.dngettext(IxwayWeb.Gettext, "errors", msg, msg, count, opts)
    else
      Gettext.dgettext(IxwayWeb.Gettext, "errors", msg, opts)
    end
  end

  @doc "Renders a named, keyboard-accessible explanation shared by panel headings and metric tiles."
  attr :label, :string, required: true
  attr :align, :atom, default: :start, values: [:start, :end]
  attr :id, :string, default: nil
  attr :class, :any, default: nil
  slot :inner_block, required: true

  @spec info_popover(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def info_popover(assigns) do
    ~H"""
    <span class={["ix-info", @align == :end && "ix-info-end", @class]}>
      <button type="button" class="ix-info-btn" aria-label={@label} aria-describedby={@id}>
        <.icon name="hero-information-circle" class="size-4" />
      </button>
      <span id={@id} role="note" popover="manual" data-align={@align} class="ix-info-pop">
        <span class="ix-info-box">{render_slot(@inner_block)}</span>
      </span>
    </span>
    """
  end
end
