defmodule Ixway.Demo.GatewayRehearsalBoundary do
  @moduledoc "The exact offline runtime and stored client assertions of the separate wire rehearsal."
  alias Ixway.Demo.Catalog
  alias Ixway.Gateway.{Backend, Key, Keys, ModelAlias, Registry}
  alias Ixway.Observe.RequestRecord
  alias Ixway.Repo

  @lane "loopback-v1"
  @cases ~w(buffered streamed failover keepalive interrupted translated)
  @doc "Identifies the loopback protocol used by this rehearsal."
  @spec lane() :: String.t()
  def lane, do: @lane

  @doc "Names the rehearsal dataset separately from other synthetic traffic."
  @spec dataset_id() :: String.t()
  def dataset_id, do: Catalog.dataset_id() <> ":gateway:1"

  @doc "Lists the authored wire cases in execution order."
  @spec cases() :: [String.t()]
  def cases, do: @cases

  @doc "Checks the requested profile and lane before starting a listener."
  @spec profile?(specification :: term()) :: boolean()
  def profile?(%{"profile" => "gateway-rehearsal", "lane" => @lane}), do: true
  def profile?(_), do: false

  @doc "Binds the profile and lane to the current synthetic catalog."
  @spec specification() :: %{String.t() => String.t()}
  def specification,
    do: %{
      "profile" => "gateway-rehearsal",
      "lane" => @lane,
      "catalog_sha256" => Catalog.fingerprint()
    }

  @doc "Returns the namespace reserved for temporary rehearsal credentials."
  @spec key_prefix() :: String.t()
  def key_prefix, do: Catalog.namespace() <> ":gateway-rehearsal:"

  @doc "Generates a fresh, identifiable rehearsal key name."
  @spec key_name() :: String.t()
  def key_name, do: key_prefix() <> Ecto.UUID.generate()

  @doc "Returns the application and workflow assertions carried on synthetic requests."
  @spec assertions() :: %{
          application_name: String.t(),
          environment: String.t(),
          release: String.t(),
          workflow_version: String.t()
        }
  def assertions do
    %{
      application_name: Catalog.namespace() <> ":gateway-rehearsal",
      environment: "synthetic-gateway-rehearsal",
      release: Catalog.fingerprint(),
      workflow_version: @lane
    }
  end

  @doc "Selects the authored employee scenario behind the rehearsal."
  @spec job() :: map()
  def job, do: Enum.find(Catalog.scenarios(), &(&1.employee_id == "e07"))

  @doc "Names the workflow for a case within the selected scenario."
  @spec workflow(case_id :: String.t()) :: String.t()
  def workflow(case_id), do: job().id <> "/" <> case_id

  @doc "Lists the workflow names accepted when verifying recorded requests."
  @spec workflows() :: [String.t()]
  def workflows, do: Enum.map(@cases, &workflow/1)

  @doc "Names the primary synthetic model."
  @spec model() :: String.t()
  def model, do: "ixway-demo/gateway-efficient-v2"

  @doc "Names the synthetic model served by the fallback endpoint."
  @spec fallback_model() :: String.t()
  def fallback_model, do: "ixway-demo/gateway-capable-v2"

  @doc "Names the route used to exercise fallback."
  @spec alias_name() :: String.t()
  def alias_name, do: "ixway/demo-gateway-fallback"

  @doc "Constructs the rehearsal topology with both backends on the supplied stub."
  @spec runtime(stub_url :: String.t()) :: keyword()
  def runtime(stub_url) do
    [
      backends: [
        backend("demo-gateway-primary", stub_url <> "/primary", model(), 10),
        backend("demo-gateway-fallback", stub_url <> "/fallback", fallback_model(), 20)
      ],
      aliases: [
        %{
          name: alias_name(),
          targets: [
            %{backend: "demo-gateway-primary", model: model()},
            %{backend: "demo-gateway-fallback", model: fallback_model()}
          ]
        }
      ],
      intents: [],
      policies: [],
      baseline: nil,
      raw_capture: true,
      stream_keepalive_ms: 50
    ]
  end

  defp backend(id, url, model, priority),
    do: %{
      id: id,
      base_url: url,
      models: [model],
      dialect: :anthropic,
      engine: :local,
      location: :local,
      lifecycle: :ready,
      auth: :none,
      credentials: [],
      telemetry: nil,
      supports_count_tokens: false,
      receive_timeout_ms: 2_000,
      priority: priority
    }

  @doc "Checks the exact topology, distinct loopback listeners and short-lived rehearsal key."
  @spec safe_allowance?(allowance :: term()) :: boolean()
  def safe_allowance?(
        %{
          gateway: gateway,
          key_name: name,
          key_expires_at: expiry,
          stub_url: stub,
          gateway_url: url
        } = allowance
      ) do
    Map.keys(allowance) |> Enum.sort() ==
      Enum.sort([:gateway, :key_name, :key_expires_at, :stub_url, :gateway_url]) and
      loopback_url?(stub) and loopback_url?(url) and stub != url and
      gateway == runtime(stub) and owned_name?(name) and bounded_expiry?(expiry)
  end

  def safe_allowance?(_), do: false

  defp loopback_url?(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{
        scheme: "http",
        host: "127.0.0.1",
        port: port,
        path: path,
        userinfo: nil,
        query: nil,
        fragment: nil
      } ->
        is_integer(port) and port in 1..65_535 and path in [nil, ""]

      _ ->
        false
    end
  end

  defp loopback_url?(_), do: false

  defp bounded_expiry?(%DateTime{} = expiry) do
    seconds = DateTime.diff(expiry, DateTime.utc_now())
    seconds > 0 and seconds <= 300
  end

  defp bounded_expiry?(_), do: false

  @doc "Checks for a generated key name in the rehearsal namespace."
  @spec owned_name?(name :: term()) :: boolean()
  def owned_name?(name) when is_binary(name) do
    prefix = key_prefix()

    with true <- String.starts_with?(name, prefix),
         suffix <- String.replace_prefix(name, prefix, ""),
         {:ok, ^suffix} <- Ecto.UUID.cast(suffix),
         do: true,
         else: (_ -> false)
  end

  def owned_name?(_), do: false

  @doc "Reads the current rehearsal allowance, if installed."
  @spec allowance() :: map() | nil
  def allowance, do: Application.get_env(:ixway, :demo_runtime, %{})[:gateway_rehearsal]

  @doc "Verifies that the configured gateway still matches a valid rehearsal allowance."
  @spec runtime_safe?() :: boolean()
  def runtime_safe? do
    current = allowance()
    safe_allowance?(current) and Application.get_env(:ixway, Ixway.Gateway) == current.gateway
  end

  @doc "Also requires the live registry to match the rehearsal topology."
  @spec running_safe?() :: boolean()
  def running_safe? do
    current = allowance()
    runtime_safe?() and registry_matches?(current.gateway)
  end

  defp registry_matches?(gateway) do
    snapshot = Registry.snapshot()

    expected =
      Map.new(gateway[:backends], fn config -> {config.id, Backend.from_config!(config)} end)

    aliases =
      Map.new(gateway[:aliases], fn config -> {config.name, ModelAlias.from_config!(config)} end)

    Map.take(snapshot, [
      :backends,
      :aliases,
      :intents,
      :catalog_defaults,
      :intent_mappings,
      :baseline,
      :rejected_backends
    ]) ==
      %{
        backends: expected,
        aliases: aliases,
        intents: %{},
        catalog_defaults: %{},
        intent_mappings: %{},
        baseline: nil,
        rejected_backends: []
      }
  end

  @doc "Validates dataset ownership, permitted key states and every recorded request before proceeding."
  @spec owned_rows(dataset :: String.t(), specification :: map(), phase :: atom()) ::
          :ok | {:error, :foreign_gateway_rehearsal_data}
  def owned_rows(dataset, specification, phase) do
    with true <- dataset == dataset_id() and specification == specification(),
         keys <- Repo.all(Key),
         true <- Enum.all?(keys, &owned_key?(&1, phase)),
         true <- Enum.count(keys, &(&1.status == "active")) <= 1,
         true <- Enum.all?(Repo.all(RequestRecord), &owned_request?(&1, keys)) do
      :ok
    else
      _ -> {:error, :foreign_gateway_rehearsal_data}
    end
  end

  defp owned_key?(key, phase) do
    owned_name?(key.name) and key.custody_kind == "system" and
      is_nil(key.owner_user_id) and is_nil(key.service_custodian_user_id) and
      key.raw_capture == true and key_status?(key, phase)
  end

  defp key_status?(%Key{status: "revoked"}, _phase), do: true

  defp key_status?(%Key{status: "active"} = key, :gateway_rehearsal) do
    case allowance() do
      %{key_name: name, key_expires_at: expiry} ->
        key.name == name and key.expires_at == expiry and bounded_expiry?(expiry)

      _ ->
        false
    end
  end

  defp key_status?(_, _), do: false

  defp owned_request?(row, keys) do
    expected = assertions()

    row.virtual_key_id in Enum.map(keys, & &1.id) and
      row.application_name == expected.application_name and
      row.environment == expected.environment and
      row.release == expected.release and row.workflow_version == expected.workflow_version and
      row.workflow_name in workflows() and owned_dispatch?(row)
  end

  defp owned_dispatch?(row) do
    row.requested_model in [model(), alias_name()] and
      row.backend_id in ["demo-gateway-primary", "demo-gateway-fallback"] and
      row.resolved_model in [model(), fallback_model()] and owned_pricing?(row)
  end

  # Older rehearsal receipts and requests without complete usage carry no total.
  defp owned_pricing?(%{unpriced: true, cost_usd: nil}), do: true
  defp owned_pricing?(row), do: local_policy?(row)

  @doc """
  Whether the mock request settled under the local token pricing policy
  (ADR-0300), whichever outcome the operator chose: $0.00 by policy, an API
  catalogue estimate, or unpriced for want of a declared rate. A receipt from
  before the policy carries the $0 `local_default` (`local_default?/1`).
  """
  @spec local_policy?(row :: RequestRecord.t()) :: boolean()
  def local_policy?(%{
        unpriced: false,
        cost_provenance: "policy_zero",
        cost_usd: %Decimal{} = cost
      }),
      do: Decimal.equal?(cost, 0)

  def local_policy?(%{
        unpriced: false,
        cost_basis: "estimated_api_equivalent",
        cost_usd: %Decimal{}
      }),
      do: true

  def local_policy?(%{unpriced: true, cost_usd: nil, cost_basis: "local_price_undeclared"}),
    do: true

  def local_policy?(row), do: local_default?(row)

  @doc "Whether the mock request settled at the $0 local token default releases before ADR-0300 recorded."
  @spec local_default?(row :: RequestRecord.t()) :: boolean()
  def local_default?(%{
        unpriced: false,
        cost_provenance: "local_default",
        cost_usd: %Decimal{} = cost
      }),
      do: Decimal.equal?(cost, 0)

  def local_default?(_), do: false

  @doc "Requires an empty request history for a new rehearsal."
  @spec fresh?() :: :ok | {:error, :gateway_rehearsal_already_ran}
  def fresh? do
    if Repo.exists?(RequestRecord), do: {:error, :gateway_rehearsal_already_ran}, else: :ok
  end

  @doc "Revokes the named rehearsal key if it is still active."
  @spec revoke(allowance :: %{required(:key_name) => String.t()}) ::
          :ok | {:ok, Key.t()} | {:error, term()}
  def revoke(allowance) do
    case Repo.get_by(Key, name: allowance.key_name) do
      %Key{status: "active"} -> Keys.revoke_key_system(allowance.key_name)
      _ -> :ok
    end
  end
end
