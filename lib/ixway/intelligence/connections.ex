defmodule Ixway.Intelligence.Connections do
  @moduledoc """
  Standalone Intelligence connection definitions. Saving a definition grants no
  client access and schedules no work. A feature selects a particular revision;
  changing its destination invalidates that selection until reviewed.
  """

  alias Ixway.Gateway.{Backend, FleetConfig, Registry}
  alias Ixway.Operator.{CredentialDestination, Settings}

  @setting "intelligence.connections"
  @prefix "ixway-intelligence/"
  @local ~w(network same_host)
  @name ~r/\A[a-zA-Z0-9][a-zA-Z0-9_.-]{0,63}\z/
  @secret ~r/\A[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}\z/

  @doc "Returns the settings key for standalone Intelligence connections."
  @spec setting() :: String.t()
  def setting, do: @setting

  @doc "Reads the current map of named connection definitions."
  @spec list() :: map()
  def list, do: Settings.value!(@setting)

  @doc "Recognizes the namespace reserved for private connection selectors."
  @spec private?(term()) :: boolean()
  def private?(@prefix <> _), do: true
  def private?(_), do: false

  @doc "Resolves the currently stored connection to its versioned selector."
  @spec selector(String.t()) :: String.t() | nil
  def selector(name), do: selector(name, Map.get(list(), name))

  @doc "Binds a definition to its exact reusable provider configuration, if required."
  @spec selector(String.t(), map() | nil) :: String.t() | nil
  def selector(name, %{"kind" => "existing", "backend" => id, "model" => model} = entry) do
    with {:ok, backend} <- Registry.backend(id),
         true <- reusable?(backend, model) do
      reference(name, entry, backend)
    else
      _ -> nil
    end
  end

  def selector(name, %{} = entry), do: reference(name, entry, nil)
  def selector(_name, _absent), do: nil

  # Include the exact existing provider binding without retaining its credential
  # or including it in a URL or API response. Selections do not depend on order,
  # unrelated models in a catalogue, or health observations.
  defp reference(name, entry, backend) do
    identity =
      if backend do
        Map.take(backend, ~w(id provider transport_provider dialect base_url engine location
          auth credentials api_prefix upstream_path resource_group resource_authority
          deployment_revision forwarding provider_options codex_account_id subscription)a)
      end

    digest = :crypto.hash(:sha256, :erlang.term_to_binary({entry, identity}, [:deterministic]))
    @prefix <> name <> "/" <> Base.encode16(digest, case: :lower)
  end

  @doc "The concrete model used for generation metadata; the versioned selector stays on the wire."
  @spec model_id(String.t()) :: String.t()
  def model_id(@prefix <> _ = selector) do
    case Registry.intelligence_target(selector) do
      {:ok, target} -> target.model
      :error -> selector
    end
  end

  def model_id(model), do: model

  @doc "Checks connection limits, names and destination contracts before storage."
  @spec validate(term()) :: {:ok, map()} | {:error, String.t()}
  def validate(entries) when is_map(entries) and map_size(entries) <= 32 do
    with :ok <- validate_rows(entries),
         {:ok, _sources} <- build(entries, Registry.backends()) do
      {:ok, entries}
    end
  end

  def validate(_), do: {:error, "Use at most 32 named Intelligence connections."}

  defp validate_rows(entries) do
    Enum.reduce_while(entries, :ok, fn {name, entry}, _ ->
      case valid_entry?(name, entry) do
        true ->
          {:cont, :ok}

        false ->
          {:halt,
           {:error,
            "Check the connection name, model, endpoint, format and credential reference."}}
      end
    end)
  end

  defp valid_entry?(name, %{"model" => model} = entry) do
    valid_name?(name, @name) and valid_text?(model, 256) and not private?(model) and
      not String.contains?(model, "*") and valid_source?(entry)
  end

  defp valid_entry?(_, _), do: false

  defp valid_source?(%{"kind" => "existing", "backend" => id} = entry),
    do:
      Map.keys(entry) -- ~w(kind backend model) == [] and valid_text?(id, 256) and
        not private?(id)

  defp valid_source?(%{"kind" => kind, "base_url" => url, "dialect" => wire} = entry)
       when kind in ["hosted" | @local] and wire in ~w(openai_chat anthropic) do
    Map.keys(entry) -- ~w(kind model base_url dialect secret resource_group) == [] and
      valid_url?(url, kind) and valid_credential?(entry["secret"], url) and
      valid_resource?(kind, entry["resource_group"])
  end

  defp valid_source?(_), do: false

  defp valid_text?(value, max_bytes) when is_binary(value) do
    byte_size(value) in 1..max_bytes and String.trim(value) == value and
      not String.match?(value, ~r/[[:cntrl:]]/)
  end

  defp valid_text?(_value, _max_bytes), do: false
  defp valid_name?(value, regex), do: is_binary(value) and Regex.match?(regex, value)

  defp valid_url?(url, kind) do
    with true <- valid_text?(url, 2_048),
         {:ok,
          %URI{scheme: scheme, host: host, port: port, userinfo: nil, query: nil, fragment: nil}} <-
           URI.new(url) do
      port in 1..65_535 and valid_text?(host, 253) and
        (scheme == "https" or (kind in @local and scheme == "http"))
    else
      _ -> false
    end
  end

  defp valid_credential?(nil, _url), do: true

  defp valid_credential?(secret, url) do
    valid_name?(secret, @secret) and not String.starts_with?(secret, "deployment.") and
      not CredentialDestination.insecure?(url, true)
  end

  defp valid_resource?(_kind, nil), do: true
  defp valid_resource?(kind, group), do: kind in @local and valid_text?(group, 256)

  # The settings writer rejects conflicts. A later change to public topology
  # can invalidate one attachment (e.g. protecting its GPU). Publish the
  # unaffected connections and remove the unavailable one's serving authority.
  @doc false
  @spec runtime(map(), [Backend.t()]) :: {map(), map()}
  def runtime(entries, public) do
    {:ok, result} = build(entries, public, :skip_unavailable)
    result
  end

  defp build(entries, public, mode \\ :validate) do
    public_index = Map.new(public, &{&1.id, &1})

    Enum.reduce_while(Enum.sort(entries), {:ok, {%{}, %{}}}, fn {name, entry},
                                                                {:ok, {private, targets}} = acc ->
      case materialize(name, entry, public_index, private) do
        {:ok, id, target, nil} ->
          {:cont, {:ok, {private, Map.put(targets, id, target)}}}

        {:ok, id, target, backend} ->
          {:cont, {:ok, {Map.put(private, id, backend), Map.put(targets, id, target)}}}

        {:error, _reason} when mode == :skip_unavailable ->
          {:cont, acc}

        {:error, _reason} = error ->
          {:halt, error}
      end
    end)
  end

  defp materialize(
         name,
         %{"kind" => "existing", "backend" => id, "model" => model} = entry,
         public,
         _
       ) do
    with {:ok, backend} <- Map.fetch(public, id),
         true <- reusable?(backend, model) do
      {:ok, reference(name, entry, backend), %{backend: id, model: model}, nil}
    else
      _ ->
        {:error,
         "Select a served model whose provider can authenticate without a client credential."}
    end
  end

  defp materialize(name, entry, public, private) do
    ref = reference(name, entry, nil)
    backend = dedicated_backend(ref, entry)
    all = [backend | Map.values(public) ++ Map.values(private)]
    validate_shared_endpoints!(backend, all)
    FleetConfig.validate_groups!(all, Settings.value!("routing.dispatch"))
    {:ok, ref, %{backend: ref, model: entry["model"]}, backend}
  rescue
    _ in [ArgumentError, KeyError] ->
      {:error,
       "Check the endpoint configuration and shared resource group. Reuse the existing provider for protected or ungrouped shared engines."}
  end

  defp reusable?(backend, model) do
    Backend.serves?(backend, model) and
      (backend.auth != :client_passthrough or backend.credentials != [])
  end

  @doc "Validates a proposed dedicated connection for an explicit metadata listing."
  @spec discovery_backend(map()) :: {:ok, Backend.t()} | {:error, String.t()}
  def discovery_backend(%{} = entry) do
    entry = Map.put(entry, "model", "model-discovery")

    if entry["kind"] != "existing" and valid_entry?("discovery", entry),
      do: {:ok, dedicated_backend("intelligence-discovery", entry)},
      else: {:error, "Check the endpoint, format and credential reference."}
  rescue
    _ in [ArgumentError, KeyError] -> {:error, "Invalid discovery endpoint."}
  end

  defp dedicated_backend(id, entry) do
    local = entry["kind"] in @local
    dialect = if entry["dialect"] == "anthropic", do: :anthropic, else: :openai_chat

    Backend.from_config!(%{
      id: id,
      dialect: dialect,
      engine: if(local, do: :local, else: :cloud),
      location: if(local, do: :local, else: :cloud),
      models: [entry["model"]],
      base_url: entry["base_url"],
      resource_group: resource_group(entry),
      auth: auth(dialect, entry["secret"])
    })
  end

  defp resource_group(%{"resource_group" => group}) when is_binary(group), do: group

  defp resource_group(%{"kind" => kind, "base_url" => url}) when kind in @local do
    # A new revision on the same engine must compete with work still running
    # on the previous revision. Several API paths on one listener share it.
    hash =
      :crypto.hash(:sha256, :erlang.term_to_binary(origin(url))) |> Base.encode16(case: :lower)

    "intelligence-" <> hash
  end

  defp resource_group(_), do: nil

  defp auth(_dialect, nil), do: :none
  defp auth(:anthropic, secret), do: {:api_key, {:secret, secret}}
  defp auth(:openai_chat, secret), do: {:bearer, {:secret, secret}}

  defp validate_shared_endpoints!(backend, all) do
    conflict =
      Enum.any?(all, fn other ->
        other.id != backend.id and (Backend.local?(backend) or Backend.local?(other)) and
          origin(other.base_url) == origin(backend.base_url) and
          (is_nil(backend.resource_group) or backend.resource_group != other.resource_group)
      end)

    if conflict, do: raise(ArgumentError, "Shared engine requires one resource group")
  end

  @doc false
  @spec origin(url :: String.t() | nil) ::
          {String.t() | :inet.ip_address() | :loopback | nil, non_neg_integer() | nil} | nil
  def origin(nil), do: nil

  def origin(url) do
    uri = URI.parse(url)
    {canonical_host(uri.host), uri.port}
  end

  defp canonical_host(host) when is_binary(host) do
    normalized = host |> String.downcase() |> String.trim_trailing(".")

    case {normalized, :inet.parse_address(String.to_charlist(normalized))} do
      {"localhost", _} -> :loopback
      {_, {:ok, {127, _, _, _}}} -> :loopback
      {_, {:ok, {0, 0, 0, 0, 0, 0, 0, 1}}} -> :loopback
      {_, {:ok, {0, 0, 0, 0, 0, 0xFFFF, high, _}}} when div(high, 256) == 127 -> :loopback
      {_, {:ok, address}} -> address
      _ -> normalized
    end
  end

  defp canonical_host(nil), do: nil

  @doc "Resolves only a purpose's current immutable selection or an explicit synthetic check."
  @spec target(String.t(), String.t() | nil) :: {:ok, map()} | :error
  def target(@prefix <> _ = selector, role) do
    if assigned?(selector, role), do: Registry.intelligence_target(selector), else: :error
  end

  def target(_, _), do: :error

  defp assigned?(_selector, "intelligence_check"), do: true
  defp assigned?(selector, "ask"), do: Settings.value!("ask.model") == selector

  defp assigned?(selector, "extraction"),
    do:
      Settings.value!("extract.model") == selector and
        Settings.value!("extract.backend") in ["self", :self]

  defp assigned?(selector, "classification") do
    Settings.value!("extract.model") == selector and
      Settings.value!("extract.backend") in ["ladder", :ladder] and
      Settings.value!("extract.escalation") in ["self", :self]
  end

  defp assigned?(selector, "routing"), do: Registry.intelligence_judge?(selector)
  defp assigned?(_, _), do: false
end
