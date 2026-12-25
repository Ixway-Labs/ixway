defmodule Ixway.Client.Intent do
  @moduledoc """
  Builds ixway's constrained intent-addressing request contract.

  An intent is only a model identifier and request headers. Pass `model` and
  `headers` to ReqLLM, an Anthropic/OpenAI client, or another HTTP client; the
  SDK does not replace that transport.

  `latency: :interactive` emits the contract's 2,000 ms SLO. `:batch` leaves
  the SLO unset so the operator's declared batch policy remains authoritative.
  A positive integer expresses an explicit millisecond SLO.
  """

  @capabilities ~w(light standard frontier)
  @residencies ~w(any local_only)
  @required_capabilities ~w(tools vision thinking audio completion)

  @typedoc "A model identifier and headers suitable for an ixway request."
  @type t() :: %__MODULE__{model: String.t(), headers: %{String.t() => String.t()}}

  @typedoc "The invalid field and a stable reason."
  @type error() :: {atom(), :invalid | :required | :unknown}

  defstruct [:model, headers: %{}]

  @doc "Builds a validated intent request."
  @spec new(keyword()) :: {:ok, t()} | {:error, error()}
  def new(options \\ [])

  def new(options) do
    with :ok <- keyword_options(options),
         :ok <- known_options(options),
         {:ok, priority} <- optional_enum(options, :priority, ~w(interactive critical batch low)),
         {:ok, capability} <- enum(options, :capability, "standard", @capabilities),
         {:ok, dialect} <- dialect(options),
         {:ok, model} <- model(options, capability, dialect),
         {:ok, residency} <- optional_enum(options, :residency, @residencies),
         {:ok, latency} <- latency(options),
         {:ok, max_cost} <- max_cost(options),
         {:ok, required} <- required_capabilities(options) do
      headers =
        %{"x-ixway-capability" => capability}
        |> maybe_put("x-ixway-priority", priority)
        |> maybe_put("x-ixway-residency", residency)
        |> maybe_put("x-ixway-latency-slo-ms", latency)
        |> maybe_put("x-ixway-max-cost-per-mtok", max_cost)
        |> maybe_put("x-ixway-required-capabilities", required)

      {:ok, %__MODULE__{model: model, headers: headers}}
    end
  end

  @doc "Builds an intent request and raises when a constraint is invalid."
  @spec new!(keyword()) :: t()
  def new!(options \\ []) do
    case new(options) do
      {:ok, intent} ->
        intent

      # Interpolating a nil field would leave its name out of the message.
      {:error, {field, reason}} ->
        raise ArgumentError, "invalid #{Atom.to_string(field)}: #{reason}"
    end
  end

  @doc "Returns the fields commonly passed to a model client."
  @spec to_req_options(t()) :: keyword()
  def to_req_options(%__MODULE__{} = intent) do
    [model: intent.model, headers: intent.headers]
  end

  defp keyword_options(options) do
    if Keyword.keyword?(options), do: :ok, else: {:error, {:options, :invalid}}
  end

  defp known_options(options) do
    allowed =
      ~w(capability dialect model residency latency priority max_cost_per_mtok required_capabilities)a

    # nil is itself a possible key, so it cannot stand for "none found".
    case Enum.reject(Keyword.keys(options), &(&1 in allowed)) do
      [] -> :ok
      [field | _rest] -> {:error, {field, :unknown}}
    end
  end

  defp enum(options, field, default, allowed) do
    value = options |> Keyword.get(field, default) |> string_value()

    if value in allowed, do: {:ok, value}, else: {:error, {field, :invalid}}
  end

  defp optional_enum(options, field, allowed) do
    case Keyword.fetch(options, field) do
      :error -> {:ok, nil}
      {:ok, value} -> enum([{field, value}], field, nil, allowed)
    end
  end

  defp dialect(options) do
    case Keyword.get(options, :dialect, :openai) do
      dialect when dialect in [:openai, :claude] -> {:ok, dialect}
      _invalid -> {:error, {:dialect, :invalid}}
    end
  end

  defp model(options, capability, dialect) do
    case Keyword.fetch(options, :model) do
      :error -> {:ok, default_model(dialect, capability)}
      {:ok, value} -> validate_model(value)
    end
  end

  defp validate_model("ixway/" <> suffix = model) when suffix != "", do: {:ok, model}
  defp validate_model("claude-ixway-" <> suffix = model) when suffix != "", do: {:ok, model}
  defp validate_model(_model), do: {:error, {:model, :invalid}}

  defp default_model(:openai, capability), do: "ixway/#{capability}"
  defp default_model(:claude, capability), do: "claude-ixway-#{capability}"

  defp latency(options) do
    case Keyword.get(options, :latency) do
      nil ->
        {:ok, nil}

      :batch ->
        {:ok, nil}

      "batch" ->
        {:ok, nil}

      :interactive ->
        {:ok, "2000"}

      "interactive" ->
        {:ok, "2000"}

      milliseconds when is_integer(milliseconds) and milliseconds > 0 ->
        {:ok, Integer.to_string(milliseconds)}

      _invalid ->
        {:error, {:latency, :invalid}}
    end
  end

  defp max_cost(options) do
    case Keyword.get(options, :max_cost_per_mtok) do
      nil -> {:ok, nil}
      value when is_integer(value) and value > 0 -> {:ok, Integer.to_string(value)}
      value when is_float(value) and value > 0 -> {:ok, Float.to_string(value)}
      value when is_binary(value) -> validate_cost_string(value)
      _invalid -> {:error, {:max_cost_per_mtok, :invalid}}
    end
  end

  defp validate_cost_string(value) do
    case Float.parse(value) do
      {number, ""} when number > 0 -> {:ok, value}
      _invalid -> {:error, {:max_cost_per_mtok, :invalid}}
    end
  end

  defp required_capabilities(options) do
    case Keyword.get(options, :required_capabilities) do
      nil -> {:ok, nil}
      [] -> {:ok, nil}
      values when is_list(values) -> normalize_required(values)
      _invalid -> {:error, {:required_capabilities, :invalid}}
    end
  end

  defp normalize_required(values) do
    normalized = Enum.map(values, &string_value/1)

    if Enum.all?(normalized, &(&1 in @required_capabilities)) do
      {:ok, normalized |> Enum.uniq() |> Enum.join(",")}
    else
      {:error, {:required_capabilities, :invalid}}
    end
  end

  defp string_value(value) when is_atom(value), do: Atom.to_string(value)
  defp string_value(value), do: value

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
