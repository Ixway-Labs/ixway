defmodule IxwayWeb.Controls do
  @moduledoc """
  The control kit (ADR-0248 decision 3): one function component per kind of
  value, so a screen does not choose a widget per field.

  | Value | Component |
  |---|---|
  | on/off | `toggle/1` |
  | 2–4 fixed options | `segmented/1` |
  | a bounded ratio beside a live preview of its effect | `slider/1` |
  | a count or rate | `number/1` (unit, stepper, optional "No limit") |
  | a duration | `duration/1` (number + unit; stored in its base unit) |
  | a byte size | `size/1` (number + B/KiB/MiB/GiB; stored in bytes) |
  | money | `money/1` (exact amount + period; never a slider) |
  | a secret reference | `secret_picker/1` (the vault, plus "Store a new secret…") |
  | more than 7 options, or a list that grows | `picker/1` (searchable, bounded height) |
  | a known value, or one typed outside the list | `other_picker/1` (`picker/1` plus "Other…") |
  | several of a set | `picker/1` with `multiple` (`chip_select/1`) |
  | several free strings | `chips/1` |

  Plain text stays `<.input>`. `setting_control/1` draws a declared setting
  through the control its declaration names (`Ixway.Operator.SettingControl`).

  ## What a control posts

  Every control posts its value under `name`. A control that needs more than
  one field posts the rest beside it, named by suffixing the last bracketed
  segment: `setting[value]` posts `setting[value_unit]` (duration, size),
  `setting[value_none]` (the No limit switch) and
  `setting[value_other]` (the text an "Other…" choice reveals).
  `submitted_value/3` folds those back into the one raw value
  `Ixway.Operator.Settings.cast/2` reads, in the setting's stored unit, so a
  `phx-change` on a row reports one key and one value whichever control drew
  it. The server validates that value as it validates any other; nothing here
  is a bound the server does not also hold.

  Erabi owns picker search and keyboard interaction; `assets/js/picker.js`
  synchronizes the native form field across LiveView patches. The stepper,
  unit scaling and slider readout use delegated `assets/js/controls.js`
  listeners. Native fields retain form submission without JavaScript.
  """

  use Phoenix.Component

  import IxwayWeb.CoreComponents, only: [icon: 1]

  alias Ixway.Operator.SettingUnits

  @unit_values %{
    ms: "ms",
    s: "s",
    min: "min",
    h: "h",
    d: "d",
    b: "B",
    kib: "KiB",
    mib: "MiB",
    gib: "GiB"
  }

  # What the "Other…" choice posts. Never stored: `submitted_value/3` reads
  # the text box in its place.
  @other_value "__other__"

  ## Values

  @doc "The value an \"Other…\" choice posts in place of a listed one."
  @spec other_value() :: String.t()
  def other_value, do: @other_value

  @doc """
  The raw value a control posted, in its stored unit, for
  `Ixway.Operator.Settings.cast/2`. `params` is the control's form params
  (`%{"value" => …, "value_unit" => …}`) and `field` the name of its value.

  `:error` means nothing was chosen (a picker with no option ticked); a
  sentence means the input cannot be stated in the stored unit.
  """
  @spec submitted_value(control :: map(), params :: map(), field :: String.t()) ::
          {:ok, String.t()} | {:error, String.t()} | :error
  def submitted_value(control, params, field \\ "value")

  def submitted_value(%{none: %{value: none}} = control, params, field) do
    if params[field <> "_none"] == "true",
      do: {:ok, raw(none)},
      else: submitted_value(Map.delete(control, :none), params, field)
  end

  def submitted_value(%{control: :duration} = control, params, field),
    do: scaled(params, field, SettingUnits.duration_factors(), control.units, control.base)

  def submitted_value(%{control: :bytes}, params, field),
    do: scaled(params, field, SettingUnits.byte_factors(), SettingUnits.byte_units(), :b)

  def submitted_value(%{control: :money}, params, field) do
    case Map.fetch(params, field) do
      {:ok, amount} when is_binary(amount) -> {:ok, String.replace(amount, ~r/[\s$,]/u, "")}
      _missing -> :error
    end
  end

  def submitted_value(%{control: :chips}, params, field) do
    values =
      params
      |> Map.get(field, [])
      |> List.wrap()
      |> Enum.map(&String.trim(to_string(&1)))
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    {:ok, Enum.join(values, ",")}
  end

  def submitted_value(%{control: :picker, other: _type}, params, field) do
    other = @other_value

    case Map.fetch(params, field) do
      {:ok, ^other} ->
        case params |> Map.get(field <> "_other", "") |> to_string() |> String.trim() do
          "" -> :error
          typed -> {:ok, typed}
        end

      {:ok, value} when is_binary(value) ->
        {:ok, value}

      _missing ->
        :error
    end
  end

  def submitted_value(_control, params, field) do
    case Map.fetch(params, field) do
      {:ok, value} when is_binary(value) -> {:ok, value}
      _missing -> :error
    end
  end

  defp raw(nil), do: ""
  defp raw(value), do: to_string(value)

  defp scaled(params, field, factors, units, base) do
    amount = params |> Map.get(field, "") |> to_string() |> String.trim()
    unit = unit_from(params[field <> "_unit"], units, base)

    cond do
      amount == "" ->
        {:ok, ""}

      unit == :error ->
        {:error, "choose one of the listed units"}

      true ->
        # Words are not a number in any unit: pass them through untouched so
        # the setting's own validator says what it expected.
        case scale(
               Decimal.parse(amount),
               Map.fetch!(factors, unit),
               Map.fetch!(factors, base),
               base
             ) do
          :not_a_number -> {:ok, amount}
          scaled -> scaled
        end
    end
  end

  defp scale({amount, ""}, factor, base_factor, base) do
    stored = amount |> Decimal.mult(factor) |> Decimal.div(base_factor)

    if Decimal.equal?(stored, Decimal.round(stored, 0)),
      do: {:ok, stored |> Decimal.round(0) |> Decimal.to_integer() |> Integer.to_string()},
      else: {:error, "enter a whole number of #{SettingUnits.unit_label(base)}"}
  end

  defp scale(_unparsed, _factor, _base_factor, _base), do: :not_a_number

  defp unit_from(nil, _units, base), do: base

  defp unit_from(posted, units, _base) do
    Enum.find(units, :error, &(Map.fetch!(@unit_values, &1) == posted))
  end

  @doc """
  The amount and unit a duration or size shows a stored value in: the
  largest offered unit that states it exactly (`Ixway.Operator.SettingUnits`).
  """
  @spec display(control :: map(), value :: term()) :: {String.t(), atom()}
  defdelegate display(control, value), to: SettingUnits

  @doc "The value a unit posts (`:mib` → `\"MiB\"`)."
  @spec unit_value(unit :: atom()) :: String.t()
  def unit_value(unit), do: Map.fetch!(@unit_values, unit)

  @doc "A unit as a reader names it (`:min` → `\"minutes\"`)."
  @spec unit_label(unit :: atom()) :: String.t()
  defdelegate unit_label(unit), to: SettingUnits

  @doc """
  A bound in words, in the base unit: `"1–168 hours"`, `"at least 1"`.
  `nil` when the control declares no upper bound and a lower bound of 0 or 1
  would say nothing.
  """
  @spec bounds_text(control :: map()) :: String.t() | nil
  def bounds_text(%{min: min, max: max} = control),
    do: "#{format_number(min)}–#{format_number(max)}#{bound_unit(control)}"

  def bounds_text(%{min: min, step: step} = control)
      when is_integer(min) and min > 1 and is_integer(step) and step > 1,
      do: "multiples of #{step}, from #{min}#{bound_unit(control)}"

  def bounds_text(_control), do: nil

  defp bound_unit(%{control: :duration, base: base}), do: " " <> unit_label(base)
  defp bound_unit(%{unit: unit}) when is_binary(unit) and unit != "ratio", do: " " <> unit
  defp bound_unit(_control), do: ""

  defp format_number(n) when is_float(n), do: :erlang.float_to_binary(n, [:compact, decimals: 4])
  defp format_number(n), do: to_string(n)

  ## Components

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :checked, :boolean, default: false
  attr :disabled, :boolean, default: false
  attr :label, :string, default: nil, doc: "a visible label beside the switch"
  attr :rest, :global, include: ~w(form aria-describedby aria-labelledby phx-click data-confirm)

  @doc """
  An on/off switch. It always posts a value: `"false"` from a hidden field,
  `"true"` when on, so turning one off is a change like any other.
  """
  @spec toggle(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def toggle(assigns) do
    ~H"""
    <span class="ix-switch">
      <input type="hidden" name={@name} value="false" disabled={@disabled} form={@rest[:form]} />
      <input
        type="checkbox"
        id={@id}
        name={@name}
        value="true"
        role="switch"
        checked={@checked}
        disabled={@disabled}
        class="toggle"
        {@rest}
      />
      <label :if={@label} for={@id} class="text-sm">{@label}</label>
    </span>
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :any, default: nil
  attr :options, :list, required: true, doc: "`{label, value}` pairs, two to four"
  attr :disabled, :boolean, default: false
  attr :rest, :global, include: ~w(form aria-describedby aria-labelledby aria-label)

  @doc "One of two to four fixed options, all visible at once."
  @spec segmented(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def segmented(assigns) do
    ~H"""
    <div id={@id} role="radiogroup" class="join ix-segmented" {@rest}>
      <input
        :for={{{label, value}, index} <- Enum.with_index(@options)}
        type="radio"
        id={"#{@id}-#{index}"}
        name={@name}
        value={value}
        aria-label={label}
        checked={to_string(value) == to_string(@value)}
        disabled={@disabled}
        form={@rest[:form]}
        class="join-item btn btn-sm"
      />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :any, required: true
  attr :min, :any, required: true
  attr :max, :any, required: true
  attr :step, :any, default: "any"
  attr :format, :string, default: "decimal", values: ~w(decimal percent)
  attr :disabled, :boolean, default: false
  attr :rest, :global, include: ~w(form aria-describedby aria-labelledby)

  @doc """
  A bounded ratio with its value read out beside it. Use it only where the
  page shows the effect while the reader drags; elsewhere a ratio is a
  `number/1`.
  """
  @spec slider(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def slider(assigns) do
    ~H"""
    <div class="ix-slider">
      <input
        type="range"
        id={@id}
        name={@name}
        value={@value}
        min={@min}
        max={@max}
        step={@step}
        disabled={@disabled}
        data-readout={"#{@id}-readout"}
        data-format={@format}
        class="range range-sm"
        {@rest}
      />
      <output id={"#{@id}-readout"} for={@id} class="ix-slider-readout">
        {readout(@value, @format)}
      </output>
    </div>
    """
  end

  defp readout(value, "percent"), do: "#{round(to_float(value) * 100)}%"
  defp readout(value, _decimal), do: :erlang.float_to_binary(to_float(value), decimals: 2)

  defp to_float(value) when is_number(value), do: value * 1.0

  defp to_float(value) when is_binary(value) do
    case Float.parse(value) do
      {float, _rest} -> float
      :error -> 0.0
    end
  end

  defp to_float(_value), do: 0.0

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :any, default: nil
  attr :control, :map, required: true, doc: "`unit`, `min`, `max`, `step` and `none`"
  attr :disabled, :boolean, default: false
  attr :rest, :global, include: ~w(form aria-describedby aria-labelledby)

  @doc """
  A count or rate: the number with its unit, a stepper, and a "No limit"
  switch when the control declares one (`none`).
  """
  @spec number(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def number(assigns) do
    assigns =
      assigns
      |> assign(:none?, none?(assigns.control, assigns.value))
      |> assign(:shown, if(none?(assigns.control, assigns.value), do: "", else: assigns.value))

    ~H"""
    <div class="ix-number">
      <div class="join">
        <button
          type="button"
          class="join-item btn btn-sm btn-square"
          data-step="-1"
          data-step-for={@id}
          aria-label="Decrease"
          disabled={@disabled}
        >−</button>
        <input
          type="number"
          id={@id}
          name={@name}
          value={@shown}
          min={@control[:min]}
          max={@control[:max]}
          step={step(@control)}
          data-increment={@control[:step]}
          inputmode="decimal"
          disabled={@disabled}
          class="join-item input input-sm ix-number-input"
          {@rest}
        />
        <button
          type="button"
          class="join-item btn btn-sm btn-square"
          data-step="1"
          data-step-for={@id}
          aria-label="Increase"
          disabled={@disabled}
        >+</button>
      </div>
      <span :if={unit = number_unit(@control)} class="ix-unit">{unit}</span>
      <.none_switch
        :if={@control[:none]}
        id={@id}
        name={@name}
        none={@control.none}
        checked={@none?}
        disabled={@disabled}
        form={@rest[:form]}
      />
    </div>
    """
  end

  defp number_unit(%{unit: "ratio"}), do: nil
  defp number_unit(%{unit: unit}) when is_binary(unit), do: unit
  defp number_unit(_control), do: nil

  # The browser's step: a float control steps by "any" so a stored value with
  # more places than the stepper's increment is never refused before submit.
  defp step(%{step: step}) when is_integer(step), do: step
  defp step(_control), do: "any"

  defp none?(%{none: %{value: none}}, value),
    do: value == none or value in [:infinity, "infinity"]

  defp none?(_control, _value), do: false

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :none, :map, required: true
  attr :checked, :boolean, required: true
  attr :disabled, :boolean, required: true
  attr :form, :string, default: nil

  defp none_switch(assigns) do
    ~H"""
    <label class="ix-none" for={"#{@id}-none"}>
      <input
        type="hidden"
        name={aux(@name, "none")}
        value="false"
        disabled={@disabled}
        form={@form}
      />
      <input
        type="checkbox"
        id={"#{@id}-none"}
        name={aux(@name, "none")}
        value="true"
        checked={@checked}
        disabled={@disabled}
        form={@form}
        class="checkbox checkbox-sm"
      />
      {@none.label}
    </label>
    """
  end

  @doc "The name of a control's auxiliary field: `setting[value]` → `setting[value_unit]`."
  @spec aux(name :: String.t(), suffix :: String.t()) :: String.t()
  def aux(name, suffix) do
    if String.ends_with?(name, "]"),
      do: String.replace_suffix(name, "]", "_#{suffix}]"),
      else: "#{name}_#{suffix}"
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :any, default: nil, doc: "in the control's base unit"
  attr :control, :map, required: true, doc: "`base`, `units`, `min`, `max` and `none`"
  attr :disabled, :boolean, default: false
  attr :rest, :global, include: ~w(form aria-describedby aria-labelledby)

  @doc """
  A duration: a number and a unit, stored in the control's base unit. The
  unit offered first is the largest one that states the stored value exactly.
  """
  @spec duration(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def duration(assigns) do
    assigns =
      assigns
      |> assign(:factors, SettingUnits.duration_factors())
      |> update(:control, &Map.put(&1, :control, :duration))

    scaled_input(assigns)
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :any, default: nil, doc: "in bytes"
  attr :control, :map, default: %{control: :bytes, min: 1, step: 1}
  attr :disabled, :boolean, default: false
  attr :rest, :global, include: ~w(form aria-describedby aria-labelledby)

  @doc "A byte size: a number and B/KiB/MiB/GiB, stored in bytes."
  @spec size(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def size(assigns) do
    assigns =
      assigns
      |> assign(:control, Map.merge(assigns.control, %{control: :bytes, base: :b}))
      |> assign(:factors, SettingUnits.byte_factors())
      |> update(:control, &Map.put(&1, :units, SettingUnits.byte_units()))

    scaled_input(assigns)
  end

  defp scaled_input(assigns) do
    control = assigns.control
    none? = none?(control, assigns.value)
    {amount, unit} = if none?, do: {"", control.base}, else: display(control, assigns.value)
    factor = div(Map.fetch!(assigns.factors, unit), Map.fetch!(assigns.factors, control.base))

    assigns =
      assign(assigns,
        none?: none?,
        amount: amount,
        unit: unit,
        min: scaled_bound(control[:min], factor),
        max: scaled_bound(control[:max], factor),
        units:
          Enum.map(
            control.units,
            &{&1, div(Map.fetch!(assigns.factors, &1), Map.fetch!(assigns.factors, control.base))}
          )
      )

    ~H"""
    <div class="ix-scaled">
      <div class="join" data-scaled-fields inert={@none?}>
        <input
          type="number"
          id={@id}
          name={@name}
          value={@amount}
          min={@min}
          max={@max}
          step={if(@unit == @control.base, do: 1, else: "any")}
          data-base-min={@control[:min]}
          data-base-max={@control[:max]}
          inputmode="decimal"
          disabled={@disabled || @none?}
          class="join-item input input-sm ix-number-input"
          {@rest}
        />
        <IxwayWeb.CoreComponents.native_picker
          :if={length(@units) > 1}
          id={"#{@id}-unit"}
          name={aux(@name, "unit")}
          aria-label="Unit"
          data-unit-for={@id}
          disabled={@disabled}
          form={@rest[:form]}
          class="join-item select select-sm ix-unit-select"
        >
          <option
            :for={{unit, factor} <- @units}
            value={unit_value(unit)}
            data-factor={factor}
            selected={unit == @unit}
          >
            {unit_label(unit)}
          </option>
        </IxwayWeb.CoreComponents.native_picker>
      </div>
      <span :if={length(@units) == 1} class="ix-unit">{unit_label(@control.base)}</span>
      <.none_switch
        :if={@control[:none]}
        id={@id}
        name={@name}
        none={@control.none}
        checked={@none?}
        disabled={@disabled}
        form={@rest[:form]}
      />
    </div>
    """
  end

  defp scaled_bound(nil, _factor), do: nil
  defp scaled_bound(bound, 1), do: bound
  defp scaled_bound(bound, factor), do: Float.round(bound / factor, 4)

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :any, default: nil
  attr :currency, :string, default: "$"
  attr :period, :string, default: nil, doc: "a fixed period, read beside the amount"
  attr :disabled, :boolean, default: false
  attr :rest, :global, include: ~w(form aria-describedby aria-labelledby placeholder)

  slot :periods, doc: "a period control in place of the fixed `period` text"

  @doc """
  An exact amount of money and its period. Never a slider: a budget or a
  price is a number someone means exactly.
  """
  @spec money(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def money(assigns) do
    ~H"""
    <div class="ix-money">
      <label class="input input-sm ix-money-amount" for={@id}>
        <span class="text-muted">{@currency}</span>
        <input
          type="text"
          id={@id}
          name={@name}
          value={money_text(@value)}
          inputmode="decimal"
          autocomplete="off"
          disabled={@disabled}
          {@rest}
        />
      </label>
      <span :if={@period} class="ix-unit">{@period}</span>
      {render_slot(@periods)}
    </div>
    """
  end

  defp money_text(nil), do: ""

  defp money_text(value) when is_float(value),
    do: :erlang.float_to_binary(value, [:compact, decimals: 6])

  defp money_text(value), do: to_string(value)

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :any, default: nil
  attr :multiple, :boolean, default: false

  attr :options, :list,
    required: true,
    doc: "`{label, value}` or `{label, value, meta}`; meta is a muted note beside the label"

  attr :placeholder, :string, default: "Choose…"
  attr :disabled, :boolean, default: false
  attr :required, :boolean, default: false, doc: "a single choice must be made before submit"
  attr :invalid, :boolean, default: false, doc: "draws the summary in the error state"

  attr :other, :string,
    default: nil,
    doc: "a last single choice that posts `other_value/0`, as `other_picker/1` draws it"

  attr :rest, :global, include: ~w(form aria-describedby aria-labelledby)

  slot :footer, doc: "a link or action under the list, such as \"Store a new secret…\""

  @doc """
  A searchable picker over a list that grows with the deployment: models,
  keys, people, units, backends. The list has a bounded height and a search
  box; long ids truncate in the middle with the whole id in the tooltip.

  Erabi owns filtering, selection and keyboard navigation. Its native select
  keeps the existing form names and values; `multiple` posts `name[]` per
  selected option. Field labels also name the visible combobox.
  """
  @spec picker(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def picker(assigns) do
    options = Enum.map(assigns.options, &option/1)

    assigns =
      assign(assigns,
        options: options,
        values: Enum.map(List.wrap(assigns.value), &to_string/1),
        input_name: if(assigns.multiple, do: assigns.name <> "[]", else: assigns.name),
        other_value: @other_value
      )

    ~H"""
    <div class="ix-picker">
      <IxwayWeb.CoreComponents.native_picker
        id={@id}
        name={@input_name}
        multiple={@multiple}
        disabled={@disabled}
        required={@required}
        aria-invalid={@invalid && "true"}
        class={["select select-sm w-full", @invalid && "select-error"]}
        {@rest}
      >
        <option
          :if={!@multiple and !Enum.any?(@options, &(&1.value == ""))}
          value=""
          selected={@values == []}
        >
          {@placeholder}
        </option>
        <option
          :for={option <- @options}
          value={option.value}
          selected={option.value in @values}
          data-hint={option.meta}
          title={option.meta}
        >
          {option.label}
        </option>
        <option :if={@other && !@multiple} value={@other_value} selected={@other_value in @values}>
          {@other}
        </option>
      </IxwayWeb.CoreComponents.native_picker>
      {render_slot(@footer)}
    </div>
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :any, default: nil

  attr :options, :list,
    required: true,
    doc: "`{label, value}` or `{label, value, meta}`, as `picker/1` takes them"

  attr :type, :string, default: "text", values: ~w(text url), doc: "the typed value's input type"
  attr :none_label, :string, default: "Not set", doc: "the first choice, which posts `\"\"`"
  attr :other_label, :string, default: "Other value", doc: "the text box's accessible name"
  attr :pattern, :string, default: nil, doc: "an HTML pattern for the typed value"
  attr :disabled, :boolean, default: false
  attr :rest, :global, include: ~w(form aria-describedby aria-labelledby)

  @doc """
  `picker/1` over the values the deployment knows, with a last "Other…" choice
  that reveals a mono text box for one it does not. For a nullable string
  whose usual values can be listed but not closed: a model, an endpoint.

  It posts `name` as the picker does, plus `name_other` (the box). Choosing
  Other posts `other_value/0`, and `submitted_value/3` reads the box in its
  place, so a form's handler still sees one string. Other with nothing typed
  stages nothing; the first choice (`none_label`) posts `""` and clears.

  A value that is not in the list renders as Other with the value in the box,
  so a stored value is never dropped or blanked by a list that changed. The
  box shows only while Other is chosen (CSS `:has`); choosing Other moves
  focus to it (`assets/js/controls.js`).
  """
  @spec other_picker(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def other_picker(assigns) do
    stored = to_string(assigns.value || "")
    listed = Enum.map(assigns.options, &option(&1).value)
    other? = stored != "" and stored not in listed

    assigns =
      assign(assigns,
        options: [{assigns.none_label, ""} | assigns.options],
        picked: if(other?, do: @other_value, else: stored),
        typed: if(other?, do: stored, else: "")
      )

    ~H"""
    <div class="ix-other-picker" data-other-picker>
      <.picker
        id={@id}
        name={@name}
        value={@picked}
        options={@options}
        other="Other…"
        disabled={@disabled}
        {@rest}
      />
      <input
        type={@type}
        id={"#{@id}-other-input"}
        name={aux(@name, "other")}
        value={@typed}
        data-picker-other-input
        phx-debounce="blur"
        spellcheck="false"
        autocomplete="off"
        aria-label={@other_label}
        aria-describedby={@rest[:"aria-describedby"]}
        pattern={@pattern}
        placeholder={if(@type == "url", do: "https://…", else: "Type a value")}
        disabled={@disabled}
        form={@rest[:form]}
        class="input input-bordered input-sm w-full font-mono ix-other-input"
      />
    </div>
    """
  end

  attr :field, Phoenix.HTML.FormField, default: nil
  attr :id, :string, default: nil
  attr :name, :string, default: nil
  attr :value, :any, default: nil
  attr :label, :string, required: true

  attr :options, :list,
    required: true,
    doc: "as `<.input type=\"select\">` takes them, groups included"

  attr :prompt, :string, default: nil, doc: "shown while nothing is chosen; posts \"\" then"
  attr :multiple, :boolean, default: false
  attr :disabled, :boolean, default: false
  attr :required, :boolean, default: false
  attr :rest, :global, include: ~w(form)

  @doc """
  `picker/1` in a labelled form field: the drop-in for an `<.input
  type="select">` (or a checkbox group, with `multiple`) whose options grow
  with the deployment. It posts under the same name, so the form's handler
  is unchanged; with a `prompt` it posts `""` while nothing is chosen, as the
  select's prompt option did.
  """
  @spec field_picker(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def field_picker(assigns) do
    field = assigns.field

    # A field's errors show once it has been used, as `<.input>`'s do.
    errors =
      if field && Phoenix.Component.used_input?(field),
        do: Enum.map(field.errors, &IxwayWeb.CoreComponents.translate_error/1),
        else: []

    assigns =
      assigns
      |> assign(:errors, errors)
      |> assign(:id, assigns.id || (field && field.id))
      |> assign(:name, assigns.name || (field && field.name))
      |> assign(:value, if(field && is_nil(assigns.value), do: field.value, else: assigns.value))
      |> assign(:options, flatten(assigns.options))

    ~H"""
    <div class="fieldset ix-field mb-2">
      <span id={"#{@id}-label"} class="label ix-label mb-1">{@label}</span>
      <input
        :if={@prompt && !@multiple}
        type="hidden"
        name={@name}
        value=""
        disabled={@disabled}
        form={@rest[:form]}
      />
      <.picker
        id={@id}
        name={@name}
        value={@value}
        options={@options}
        multiple={@multiple}
        placeholder={@prompt || "Choose…"}
        disabled={@disabled}
        required={@required}
        invalid={@errors != []}
        aria-labelledby={"#{@id}-label"}
        {@rest}
      />
      <p :for={message <- @errors} class="ix-error mt-1.5 text-error">{message}</p>
    </div>
    """
  end

  # `options_for_select/2` shapes: a group (`{"backend", [...]}`) becomes its
  # options with the group as their note.
  defp flatten(options) do
    Enum.flat_map(options, fn
      {group, nested} when is_list(nested) ->
        Enum.map(nested, fn
          {label, value} -> {label, value, to_string(group)}
          value -> {value, value, to_string(group)}
        end)

      option ->
        [option]
    end)
  end

  defp option({label, value}), do: %{label: to_string(label), value: to_string(value), meta: nil}

  defp option({label, value, meta}),
    do: %{label: to_string(label), value: to_string(value), meta: meta}

  defp option(value), do: %{label: to_string(value), value: to_string(value), meta: nil}

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :list, default: []
  attr :options, :list, required: true
  attr :placeholder, :string, default: "Choose…"
  attr :disabled, :boolean, default: false
  attr :rest, :global, include: ~w(form aria-describedby aria-labelledby)

  @doc """
  Several of a set, chosen from a searchable list, with the chosen ones shown
  as chips above it. Posts `name[]` per chosen option, as a checkbox group did.
  """
  @spec chip_select(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def chip_select(assigns),
    do:
      picker(
        Map.merge(assigns, %{
          multiple: true,
          required: false,
          invalid: false,
          other: nil,
          footer: []
        })
      )

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :list, default: []
  attr :placeholder, :string, default: "Add…"
  attr :disabled, :boolean, default: false
  attr :rest, :global, include: ~w(form aria-describedby aria-labelledby)

  @doc """
  Several free strings, one chip each. Erabi owns adding and removing them
  and posts the current selection as `name[]`.
  """
  @spec chips(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def chips(assigns) do
    ~H"""
    <Erabi.Components.tags
      id={@id}
      name={@name}
      value={@value}
      options={@value}
      create
      placeholder={@placeholder}
      disabled={@disabled}
      {@rest}
    />
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :string, default: ""
  attr :secrets, :list, required: true, doc: "names of the stored secrets"
  attr :store_href, :string, required: true
  attr :disabled, :boolean, default: false
  attr :rest, :global, include: ~w(form aria-describedby aria-labelledby)

  @doc """
  A secret reference: picks a name from the vault, never a value. A stored
  name the vault no longer holds stays visible, marked, so a broken
  reference reads as broken.
  """
  @spec secret_picker(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def secret_picker(assigns) do
    stored = to_string(assigns.value || "")

    missing =
      if stored != "" and stored not in assigns.secrets,
        do: [{stored, stored, "not in the vault"}],
        else: []

    assigns =
      assign(
        assigns,
        :options,
        [{"None", ""} | missing] ++ Enum.map(assigns.secrets, &{&1, &1})
      )

    ~H"""
    <.picker
      id={@id}
      name={@name}
      value={@value || ""}
      options={@options}
      placeholder="None"
      aria-label="Stored secrets"
      disabled={@disabled}
      {@rest}
    >
      <:footer>
        <.link navigate={@store_href} class="link text-sm ix-picker-footer">
          Store a new secret…
        </.link>
      </:footer>
    </.picker>
    """
  end

  ## Row actions

  attr :id, :string,
    required: true,
    doc: "the wrapper; the button is `<id>-button`, the menu `<id>-items`"

  attr :label, :string, required: true, doc: "the accessible name: \"Actions for key ci-runner\""

  attr :align, :atom,
    default: :end,
    values: [:start, :end],
    doc: "the button edge the menu hangs from"

  attr :class, :any, default: nil

  slot :item, required: true do
    attr :label, :string, required: true
    attr :icon, :string
    attr :navigate, :string
    attr :patch, :string, doc: "a patch within the current LiveView"
    attr :href, :string
    attr :click, :any, doc: "an event name or a `Phoenix.LiveView.JS`"
    attr :values, :map, doc: "sent as `phx-value-*`"
    attr :target, :any, doc: "`phx-target`"
    attr :danger, :boolean, doc: "a destructive act: error colour, and a label that names the act"
    attr :confirm, :string, doc: "a confirmation question (`data-confirm`)"
    attr :disabled, :boolean
    attr :id, :string
  end

  @doc """
  A row's ⋯ menu: everything a row offers beyond its primary action.

  A row's click runs its primary action (an editable row opens its editor);
  every other act, navigation included, is a named item here, so a row never
  carries a cluster of inline buttons. The menu is a native popover in the
  top layer, so a table's `overflow-x-auto` or a panel's corners never clip
  it, and it closes on Escape, on an outside click and once an item runs,
  returning focus to the button. `assets/js/popovers.js` places it against
  the button and moves between items with the arrow keys. Clicks inside it
  never reach the row (`assets/js/row_links.js` leaves popovers alone).
  """
  @spec row_menu(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def row_menu(assigns) do
    assigns = assign(assigns, :menu_id, assigns.id <> "-items")

    ~H"""
    <div id={@id} class={["ix-row-menu", @class]}>
      <button
        id={@id <> "-button"}
        type="button"
        class="btn btn-ghost btn-xs btn-square ix-row-menu-btn"
        aria-label={@label}
        title={@label}
        aria-haspopup="menu"
        popovertarget={@menu_id}
      >
        <.icon name="hero-ellipsis-horizontal" class="size-4" />
      </button>
      <ul
        id={@menu_id}
        popover="auto"
        role="menu"
        aria-label={@label}
        data-align={@align}
        class="menu menu-sm ix-row-menu-pop"
      >
        <li :for={item <- @item} role="none" class={[item[:disabled] && "menu-disabled"]}>
          <.row_menu_item item={item} />
        </li>
      </ul>
    </div>
    """
  end

  # Every item owns an icon column, so labels align whether or not one has an icon.
  defp row_menu_icon(%{icon: nil} = assigns) do
    ~H"""
    <span class="ix-row-menu-gap size-4" aria-hidden="true"></span>
    """
  end

  defp row_menu_icon(assigns) do
    ~H"""
    <.icon name={@icon} class="size-4" />
    """
  end

  attr :item, :map, required: true

  defp row_menu_item(%{item: item} = assigns) do
    assigns =
      assign(assigns,
        class: [item[:danger] && "text-error"],
        values: for({key, value} <- item[:values] || %{}, do: {"phx-value-#{key}", value}),
        kind:
          cond do
            item[:disabled] -> :button
            item[:navigate] -> :navigate
            item[:patch] -> :patch
            item[:href] -> :href
            true -> :button
          end
      )

    ~H"""
    <.link
      :if={@kind == :navigate}
      id={@item[:id]}
      navigate={@item.navigate}
      role="menuitem"
      class={@class}
      data-confirm={@item[:confirm]}
    >
      <.row_menu_icon icon={@item[:icon]} />{@item.label}
    </.link>
    <.link
      :if={@kind == :patch}
      id={@item[:id]}
      patch={@item.patch}
      role="menuitem"
      class={@class}
      data-confirm={@item[:confirm]}
    >
      <.row_menu_icon icon={@item[:icon]} />{@item.label}
    </.link>
    <.link
      :if={@kind == :href}
      id={@item[:id]}
      href={@item.href}
      role="menuitem"
      class={@class}
      data-confirm={@item[:confirm]}
    >
      <.row_menu_icon icon={@item[:icon]} />{@item.label}
    </.link>
    <button
      :if={@kind == :button}
      id={@item[:id]}
      type="button"
      role="menuitem"
      class={@class}
      disabled={@item[:disabled]}
      phx-click={@item[:click]}
      phx-target={@item[:target]}
      data-confirm={@item[:confirm]}
      {@values}
    >
      <.row_menu_icon icon={@item[:icon]} />{@item.label}
    </button>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true, doc: "the whole visible text: \"Add feed\""
  attr :click, :any, required: true, doc: "an event name or a `Phoenix.LiveView.JS`"
  attr :values, :map, default: %{}, doc: "sent as `phx-value-*`"
  attr :disabled, :boolean, default: false

  attr :class, :any,
    default: nil,
    doc: ~s(added to `btn btn-sm`: `"btn-outline"` where it sits on the page, not a panel)

  attr :rest, :global, include: ~w(phx-target)

  @doc """
  A panel's "Add <thing>" button, for its `:actions` slot. It opens the
  thing's form in an `editor_surface` dialog; a panel never keeps an add form
  open at its foot.
  """
  @spec add_button(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def add_button(assigns) do
    assigns =
      assign(assigns, :value_attrs, for({k, v} <- assigns.values, do: {"phx-value-#{k}", v}))

    ~H"""
    <button
      id={@id}
      type="button"
      class={["btn btn-sm", @class]}
      phx-click={@click}
      disabled={@disabled}
      {@value_attrs}
      {@rest}
    >
      <.icon name="hero-plus" class="size-4" /> {@label}
    </button>
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :string, default: ""
  attr :rows, :integer, default: 5
  attr :disabled, :boolean, default: false
  attr :rest, :global, include: ~w(form aria-describedby aria-labelledby)

  @doc "A whole JSON document, for import and export. Not a control for one value."
  @spec json(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def json(assigns) do
    ~H"""
    <textarea
      id={@id}
      name={@name}
      rows={@rows}
      spellcheck="false"
      disabled={@disabled}
      class="textarea textarea-bordered w-full font-mono text-xs"
      {@rest}
    >{@value}</textarea>
    """
  end
end
