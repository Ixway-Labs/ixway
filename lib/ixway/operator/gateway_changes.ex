defmodule Ixway.Operator.GatewayChanges do
  @moduledoc """
  Checked topology writes that a Configure page and a control-MCP plan share
  (ADR-0281 decision 5): adding or editing a provider, changing a backend's
  lifecycle, and changing or enabling a model.

  `Ixway.Operator.Connections` writes the topology under its lock but takes
  only an actor id. The functions here are the checked layer above it. Each
  one:

  * re-checks the caller's current authority for the topology document
    (`Settings.authority("gateway.topology")`, assurance included) through
    `Ixway.Access.with_authority/4`;
  * fences on its target's state under the topology lock, so a stale page
    and a stale plan are refused alike;
  * on a managed installation, checks a provider's base URL with
    `Ixway.EgressGuard` before the write, in addition to the persistence
    boundary's own refusals (`Ixway.ManagedPolicy.Gateway`).

  A lifecycle change that leaves a routing profile with no ready target is
  not refused: draining or disabling a failing provider must stay possible
  during an incident even when it is a profile's only target. Its
  consequences lead with a warning naming each such profile and who reaches
  it (`lifecycle_consequences/3`), so a person approving it sees that those
  requests will be refused.

  Consequence sentences live here too, so a page's review entry and a plan's
  description read the same text. The change log's source comes from
  `Ixway.Changes.source/1`: a write made while a plan is applied is marked
  `"mcp"` and carries the plan id.
  """

  import Ecto.Query

  alias Ixway.{Access, EgressGuard, ManagedPolicy, Repo}
  alias Ixway.Execution.Project
  alias Ixway.Gateway.Backend
  alias Ixway.Gateway.Qualification.Contract

  alias Ixway.Operator.{
    Connections,
    GatewayConfig,
    GatewayEditor,
    ModelDiscovery,
    ProviderPricing,
    Secret,
    Settings
  }

  alias Ixway.Org.RoutingPolicy.Tree
  alias Ixway.Security.CredentialEnv

  @topology "gateway.topology"
  @profile_fields ~w(revision quantization context_tokens prefill_tps decode_tps load_ms source_ref)
  @setting_fields ~w(max_in_flight reasoning_effort thinking thinking_budget)
  @env_name ~r/\A[A-Za-z_][A-Za-z0-9_]{0,127}\z/
  @absent "absent"
  @lifecycles ~w(ready draining disabled)
  @plan_edit_fields ~w(id original_id base_url label provider dialect api_prefix transport_provider models auth secret credential_env auth_scheme subscription_policy)
  @plan_connection_fields ~w(base_url label provider dialect api_prefix transport_provider)

  @enabled_consequence "Clients can request this model here. It joins a routing profile only when you add it."

  @typedoc """
  How a provider is being added. `:page` is the Add-provider wizard, which
  may store a new credential in the same step. `:plan` is a control-MCP
  plan: it names an existing provider secret or, on a self-run install, an
  environment variable that resolves now.
  """
  @type mode :: :page | :plan

  # ── Authority ──

  @doc "The action a scope must hold to write the topology."
  @spec authority(scope :: Ixway.Accounts.Scope.t() | nil) :: atom()
  def authority(scope), do: Settings.effective_authority(scope, Settings.authority(@topology))

  @doc """
  Whether the scope's role may write the topology, without the assurance a
  write needs. A control-MCP token's scope is never assured, so a plan is
  checked with this at planning and with `authority/1` at apply.
  """
  @spec permitted?(scope :: Ixway.Accounts.Scope.t() | nil) :: boolean()
  def permitted?(scope), do: Access.permitted_for?(scope, authority(scope), nil)

  # ── Providers ──

  @doc """
  Adds a provider connection as `scope`, from the connection form's fields
  (`Connections.add_provider/2`).

  Options:

  * `:mode` (`t:mode/0`, default `:plan`). In `:plan` mode a new credential,
    a raw `credential` value, an edit of an existing connection and, on a
    managed install, an environment reference are refused, and an
    environment variable must resolve now.

  The fence is the connection's id: it must be free when the write takes the
  topology lock. Nothing else in the document is fenced, so a plan's earlier
  topology operations, or another person's edit to another object, do not
  make the addition stale; the connection is re-validated against the
  locked document instead.
  """
  @spec add_provider(scope :: Ixway.Accounts.Scope.t() | nil, params :: map(), opts :: keyword()) ::
          {:ok, map()} | {:error, term()}
  def add_provider(scope, params, opts \\ []) when is_map(params) do
    mode = Keyword.get(opts, :mode, :plan)

    with :ok <- credential_source(params, mode, :apply),
         :ok <- egress(params) do
      Access.with_authority(scope, authority(scope), nil, fn ->
        Connections.add_provider(params, actor_id(scope),
          check: &provider_fence(&1, params["id"])
        )
      end)
    end
  end

  @doc """
  Checks a provider connection exactly as `add_provider/3` would, without
  writing, and returns the backend object it would store. It reads only
  local state, except that a managed install resolves the base URL's name
  (`Ixway.EgressGuard`). `opts[:document]` is the topology to check against
  (default: the stored one); a plan passes the topology its earlier
  operations will leave.
  """
  @spec check_provider(params :: map(), opts :: keyword()) :: {:ok, map()} | {:error, term()}
  def check_provider(params, opts \\ []) when is_map(params) do
    mode = Keyword.get(opts, :mode, :plan)
    id = params["id"]

    document = Keyword.get_lazy(opts, :document, &Connections.stored_document/0)

    with :ok <- credential_source(params, mode, :describe),
         :ok <- egress(params),
         :ok <- provider_fence(document, id),
         {:ok, proposal} <- GatewayEditor.save_backend(document, params),
         :ok <- ManagedPolicy.setting_value_write(@topology, proposal) do
      {:ok, Enum.find(proposal["backends"], &(&1["id"] == id))}
    end
  end

  @doc """
  The URL a backend object sends requests to: its `base_url`, or its
  provider's default. Nil when neither is known.
  """
  @spec destination(backend :: map()) :: String.t() | nil
  def destination(%{"base_url" => url}) when is_binary(url) and url != "", do: url

  def destination(backend) when is_map(backend) do
    runtime = backend |> GatewayConfig.runtime_backend!() |> Backend.from_config!()

    runtime.base_url || Backend.default_base_url(runtime.provider)
  rescue
    # A backend object the validator refuses has no destination to state.
    ArgumentError -> nil
  end

  @doc """
  The default endpoint of a catalogue provider type (such as
  `https://api.openai.com/v1` for `"openai"`), or nil when unknown.
  """
  @spec default_base_url(provider :: String.t()) :: String.t() | nil
  def default_base_url(provider) when is_binary(provider) do
    provider |> String.to_existing_atom() |> Backend.default_base_url()
  rescue
    ArgumentError -> nil
  end

  @doc "The host a backend object sends requests to, or nil."
  @spec destination_host(backend :: map()) :: String.t() | nil
  def destination_host(backend) do
    case destination(backend) do
      nil -> nil
      url -> URI.parse(url).host
    end
  end

  @doc """
  What adding `backend` (a backend object as `check_provider/2` returns it)
  changes, in sentences the page and the plan share.
  """
  @spec provider_consequences(backend :: map()) :: [String.t()]
  def provider_consequences(backend) do
    host = destination_host(backend) || "the provider's default endpoint"

    [
      "Requests routed to #{backend["id"]} go to #{host}.",
      credential_consequence(backend["auth"], host),
      models_consequence(backend),
      projects_consequence()
    ]
    |> Enum.filter(&is_binary/1)
  end

  defp credential_consequence(%{"secret" => name}, host),
    do: "The stored credential #{name} is sent to #{host} with each of those requests."

  defp credential_consequence(%{"env" => var}, host),
    do:
      "The key in the environment variable #{var} is sent to #{host} with each of those requests."

  defp credential_consequence("client_passthrough", host),
    do: "Each client's own credential is forwarded to #{host}."

  defp credential_consequence("none", host),
    do: "No credential is sent: #{host} must accept requests without one."

  defp credential_consequence(_auth, _host), do: nil

  defp models_consequence(%{"subscription" => %{"model_selection" => "all"}}),
    do:
      "It enables all models returned by successful account model discovery, including future discoveries. Quality and access restrictions still apply."

  defp models_consequence(%{"models" => [_ | _] = models}),
    do: "It serves #{Enum.join(models, ", ")}."

  defp models_consequence(backend) do
    count = length(catalogue_models(backend))

    "It serves every chat model its provider lists in the bundled catalogue (#{count} now), " <>
      "and models the catalogue adds later."
  end

  defp projects_consequence do
    open =
      Repo.aggregate(
        from(p in Project, where: p.status == "active" and is_nil(p.allowed_models)),
        :count
      )

    "No routing profile sends traffic here until you add its models to one. " <>
      "A request that names one of its models directly can reach it from any of " <>
      "#{open} active #{if open == 1, do: "project", else: "projects"} without a model list; " <>
      "projects with a model list reach it only once you add its models there."
  end

  # A plan never carries a credential value: it names a stored provider
  # secret, on a self-run install an environment variable that resolves, or,
  # adding a server of your own, no credential at all.
  # `phase` is `:describe` while a plan is being checked and `:apply` when the
  # approved change is written. Describing must not read local state a plan's
  # author could not otherwise see: whether an environment variable is set, or
  # which secrets exist, would become an approval-free oracle. The person who
  # approves still gets the specific refusal when the change is applied.
  defp credential_source(params, :page, _phase), do: no_edit(params, :page)

  defp credential_source(params, :plan, phase) do
    with :ok <- no_edit(params, :plan),
         :ok <- no_value(params),
         do: plan_auth(params, phase)
  end

  defp no_edit(_params, :page), do: :ok

  defp no_edit(params, :plan) do
    if params["original_id"] in [nil, ""],
      do: :ok,
      else: {:error, "A plan adds a provider; it does not edit one."}
  end

  defp no_value(params) do
    if params["credential"] in [nil, ""],
      do: :ok,
      else:
        {:error,
         "A plan never carries a provider key. Store it on a credential-entry page and name the secret."}
  end

  defp plan_auth(%{"auth" => "secret", "secret" => name}, :describe) when is_binary(name),
    do: :ok

  defp plan_auth(%{"auth" => "secret", "secret" => name}, :apply) when is_binary(name) do
    case Repo.get(Secret, name) do
      %Secret{purpose: "provider"} -> :ok
      _ -> {:error, "No stored provider credential is named #{name}."}
    end
  end

  defp plan_auth(%{"auth" => "env", "credential_env" => var}, phase) when is_binary(var) do
    cond do
      ManagedPolicy.managed?() ->
        {:error,
         "A managed installation does not read keys from the host's environment. " <>
           "Store the key on a credential-entry page and name the secret."}

      not Regex.match?(@env_name, var) ->
        {:error, "Name an environment variable with letters, digits and underscores."}

      reason = reserved_env(var) ->
        {:error, reason}

      phase == :describe ->
        :ok

      not env_resolves?(var) ->
        {:error, "The environment variable #{var} is not set on this server."}

      true ->
        :ok
    end
  end

  # A server of your own that takes no key: nothing to carry or resolve.
  defp plan_auth(%{"auth" => "none"}, _phase), do: :ok

  defp plan_auth(%{"auth" => "new_secret"}, _phase),
    do:
      {:error,
       "A plan cannot store a new credential. Store it on a credential-entry page and name the secret."}

  defp plan_auth(_params, _phase),
    do:
      {:error, "Name a stored provider secret, or an environment variable on a self-run install."}

  # Only whether it is set: the value is neither returned nor logged. A name
  # Ixway owns never counts as resolving, whatever the environment holds.
  defp env_resolves?(var), do: match?({:ok, _}, CredentialEnv.fetch(var))

  defp reserved_env(var),
    do: if(CredentialEnv.reserved?(var), do: CredentialEnv.message(var, :reserved))

  defp egress(params) do
    url = params["base_url"]

    if ManagedPolicy.managed?() and is_binary(url) and url != "" do
      case EgressGuard.check_url(url) do
        :ok -> :ok
        {:error, reason} -> {:error, "The provider's base URL is refused: " <> reason}
      end
    else
      :ok
    end
  end

  defp provider_fence(document, id) do
    if Enum.any?(document["backends"] || [], &(&1["id"] == id)),
      do: {:error, "That backend ID already exists. Choose Edit backend on its row."},
      else: :ok
  end

  @doc """
  A plan's `base_url` argument: nil, or an http(s) URL with a host and no
  credentials. Reads no state.
  """
  @spec plan_base_url(url :: term()) :: {:ok, String.t() | nil} | {:error, String.t()}
  def plan_base_url(nil), do: {:ok, nil}

  def plan_base_url(url) when is_binary(url) do
    uri = URI.parse(url)

    cond do
      uri.scheme not in ["http", "https"] or uri.host in [nil, ""] ->
        {:error, "Give base_url as an http(s) URL."}

      uri.userinfo != nil ->
        {:error, "A base_url never carries credentials."}

      true ->
        {:ok, url}
    end
  end

  def plan_base_url(_url), do: {:error, "Give base_url as an http(s) URL."}

  @doc """
  Checks a base URL against the endpoint convention of the selected transport.
  OpenAI Chat names the server root (or proxy prefix): its dialect and ReqLLM
  adapter append `/v1`. A provider-native backend uses its provider's API base,
  including the provider's default path when it has one. Nil, or a provider
  with no known default, passes.
  """
  @spec endpoint_path(
          url :: String.t() | nil,
          provider :: String.t() | nil,
          dialect :: String.t() | nil
        ) :: :ok | {:error, String.t()}
  def endpoint_path(url, provider, dialect \\ nil)

  def endpoint_path(_url, _provider, "openai_chat"), do: :ok

  def endpoint_path(url, provider, _dialect) when url in [nil, ""] or provider in [nil, ""],
    do: :ok

  def endpoint_path(url, provider, _dialect) do
    expected = provider |> default_base_url() |> url_path()
    given = url_path(url)

    if expected in [nil, ""] or given != "" do
      :ok
    else
      {:error,
       "#{provider} endpoints serve their API under #{expected}; give base_url as " <>
         "#{String.trim_trailing(url, "/")}#{expected}."}
    end
  end

  defp url_path(nil), do: nil

  defp url_path(url),
    do: url |> URI.parse() |> Map.get(:path) |> to_string() |> String.trim_trailing("/")

  # ── Editing a provider ──

  @doc "Backend `id`'s object in `document`, or nil."
  @spec backend(document :: map(), id :: String.t()) :: map() | nil
  def backend(document, id), do: find_backend(document, id)

  @doc """
  The revision of one backend object in `document`: a digest of the object
  as stored, or `"absent"`. `update_provider/5` fences on it, so an edit to
  another backend, a routing profile or a default does not make a provider
  edit stale, while any edit to this backend does.
  """
  @spec backend_revision(document :: map(), id :: String.t()) :: String.t()
  def backend_revision(document, id) do
    case find_backend(document, id) do
      nil -> @absent
      backend -> Contract.digest(backend)
    end
  end

  @doc """
  The connection-form fields a plan's provider edit sends, from `backend` as
  stored and the plan's `changes`: `base_url`, `label`, `provider`,
  `dialect`, `api_prefix`, `transport_provider`, `models` (a list; empty
  follows the provider's catalogue), and either `secret` (a stored provider
  secret) or `env` (an environment variable). A changed credential keeps the
  backend's authentication scheme; without one the credential is kept.
  `subscription` replaces the subscription policy; `model_selection` sets
  only that field of the policy the edit leaves.
  """
  @spec plan_edit(backend :: map(), changes :: map()) :: map()
  def plan_edit(%{"id" => id} = backend, changes) do
    auth =
      case changes do
        %{"secret" => name} ->
          %{"auth" => "secret", "secret" => name, "auth_scheme" => scheme_of(backend)}

        %{"env" => var} ->
          %{"auth" => "env", "credential_env" => var, "auth_scheme" => scheme_of(backend)}

        _keep ->
          %{"auth" => "keep"}
      end

    changes
    |> Map.take(@plan_connection_fields)
    |> Map.merge(auth)
    |> Map.merge(%{"id" => id, "original_id" => id})
    |> put_models(changes)
    |> put_policy(backend, changes)
  end

  defp put_models(edit, %{"models" => models}) when is_list(models),
    do: Map.put(edit, "models", Enum.join(models, ", "))

  defp put_models(edit, _changes), do: edit

  defp put_policy(edit, backend, changes) do
    policy = Map.get(changes, "subscription", backend["subscription"])

    case {Map.has_key?(changes, "subscription"), changes["model_selection"], policy} do
      {_replaced, selection, %{} = policy} when is_binary(selection) ->
        Map.put(edit, "subscription_policy", Map.put(policy, "model_selection", selection))

      {true, _selection, policy} ->
        Map.put(edit, "subscription_policy", policy)

      {false, _selection, _policy} ->
        edit
    end
  end

  defp scheme_of(%{"auth" => %{"type" => type}}) when is_binary(type), do: type
  defp scheme_of(_backend), do: "recommended"

  @doc """
  Checks editing backend `id` with connection-form `changes` exactly as
  `update_provider/5` would, without writing. Returns the backend before
  and after and the document the edit leaves. It reads only local state,
  except that a managed install resolves a changed base URL's name.

  Options: `:mode` (`t:mode/0`, default `:plan`) and `:document`, the
  topology to check against (default: the stored one); a plan passes the
  topology its earlier operations will leave. In `:plan` mode the connection
  fields `plan_edit/2` sends may change, never the ID, and a credential is
  named, never carried or removed. A changed base URL, provider or dialect
  rechecks the endpoint the backend will use against its transport's
  convention (`endpoint_path/3`) and, on a managed install, with
  `Ixway.EgressGuard`.
  """
  @spec check_update(id :: String.t(), changes :: map(), opts :: keyword()) ::
          {:ok, %{before: map(), after: map(), document: map()}} | {:error, term()}
  def check_update(id, changes, opts \\ []) when is_binary(id) and is_map(changes) do
    document = Keyword.get_lazy(opts, :document, &Connections.stored_document/0)
    params = edit_params(id, changes)

    with :ok <- edit_source(params, Keyword.get(opts, :mode, :plan), :describe),
         {:ok, before} <- existing_backend(document, id),
         :ok <- edit_endpoint(before, params),
         {:ok, proposal} <- GatewayEditor.save_backend(document, params),
         :ok <- ManagedPolicy.setting_value_write(@topology, proposal) do
      {:ok, %{before: before, after: find_backend(proposal, id), document: proposal}}
    end
  end

  @doc """
  Edits backend `id` as `scope` from connection-form `changes`, as the
  provider form sends them (`Connections.add_provider/3` with
  `original_id`), refusing as `:stale_revision` when the backend's
  `backend_revision/2` under the topology lock is no longer `fence`.

  Options: `:mode` (`t:mode/0`, default `:plan`). The provider form uses
  `:page`, which may store a new credential in the same step and edit every
  connection field. Both modes check a changed base URL's path and, on a
  managed install, its host. The change is logged in the topology's setting
  history, its source through `Ixway.Changes.source/1`.
  """
  @spec update_provider(
          scope :: Ixway.Accounts.Scope.t() | nil,
          id :: String.t(),
          changes :: map(),
          fence :: String.t(),
          opts :: keyword()
        ) :: {:ok, map()} | {:error, term()}
  def update_provider(scope, id, changes, fence, opts \\ [])
      when is_binary(id) and is_map(changes) do
    params = edit_params(id, changes)

    with :ok <- edit_source(params, Keyword.get(opts, :mode, :plan), :apply),
         {:ok, before} <- existing_backend(Connections.stored_document(), id),
         :ok <- edit_endpoint(before, params) do
      Access.with_authority(scope, authority(scope), nil, fn ->
        Connections.add_provider(params, actor_id(scope),
          check: &edit_fence(&1, id, params, fence)
        )
      end)
    end
  end

  # The endpoint was checked against the object read before the lock; the
  # fence pins that object, and a path check needs no name resolution.
  defp edit_fence(document, id, params, fence) do
    with {:ok, before} <- existing_backend(document, id) do
      if backend_revision(document, id) == fence,
        do: edit_path(before, params),
        else: {:error, :stale_revision}
    end
  end

  defp edit_params(id, changes) do
    changes
    |> Map.put("original_id", id)
    |> Map.put_new("id", id)
  end

  defp existing_backend(document, id) do
    case find_backend(document, id) do
      nil -> {:error, "No provider has the ID #{id}."}
      backend -> {:ok, backend}
    end
  end

  defp edit_source(_params, :page, _phase), do: :ok

  defp edit_source(params, :plan, phase) do
    cond do
      Map.keys(params) -- @plan_edit_fields != [] ->
        {:error,
         "A plan changes a provider's connection fields, model list, credential reference " <>
           "or subscription policy only."}

      params["id"] != params["original_id"] ->
        {:error, "A plan cannot change a provider's ID."}

      true ->
        with :ok <- no_value(params), do: plan_edit_auth(params, phase)
    end
  end

  # Dropping an existing provider's credential is the page's to do, not a plan's.
  defp plan_edit_auth(%{"auth" => "none"}, _phase),
    do: {:error, "A plan cannot remove a provider's credential. Change it on the Providers page."}

  defp plan_edit_auth(%{"auth" => auth} = params, phase) when auth not in [nil, "keep"],
    do: plan_auth(params, phase)

  defp plan_edit_auth(_params, _phase), do: :ok

  # A changed base URL, provider or dialect must leave an endpoint that
  # follows its transport's convention and, on a managed install, resolves
  # to a public host. An unchanged connection was checked when it was set.
  defp edit_endpoint(before, params) do
    with :ok <- edit_path(before, params) do
      if endpoint_changed?(before, params),
        do: egress(%{"base_url" => edited(before, params, "base_url")}),
        else: :ok
    end
  end

  defp edit_path(before, params) do
    if endpoint_changed?(before, params) do
      endpoint_path(
        edited(before, params, "base_url"),
        edited(before, params, "provider"),
        edited(before, params, "dialect")
      )
    else
      :ok
    end
  end

  defp endpoint_changed?(before, params),
    do: Enum.any?(~w(base_url provider dialect), &field_changed?(before, params, &1))

  defp field_changed?(before, params, field),
    do: Map.has_key?(params, field) and trimmed(params[field]) != trimmed(before[field])

  defp edited(before, params, field),
    do: trimmed(if(Map.has_key?(params, field), do: params[field], else: before[field]))

  defp trimmed(value) when is_binary(value), do: String.trim(value)
  defp trimmed(_value), do: ""

  @doc """
  What editing a provider from `before` to `after_edit` changes, in
  sentences the page and the plan share. `document` is the topology the
  edit leaves; the routing profiles that list the backend, and the active
  keys and projects that reach them, are counted from it and the policy
  tree.
  """
  @spec update_consequences(before :: map(), after_edit :: map(), document :: map()) ::
          [String.t()]
  def update_consequences(before, after_edit, document) do
    id = after_edit["id"]
    old_host = destination_host(before) || "the provider's default endpoint"
    new_host = destination_host(after_edit) || "the provider's default endpoint"
    moved = destination(before) != destination(after_edit)
    recredentialed = before["auth"] != after_edit["auth"]

    [
      moved && "Requests routed to #{id} go to #{new_host} instead of #{old_host}.",
      (moved or recredentialed) && credential_consequence(after_edit["auth"], new_host),
      recredentialed && credential_change(before["auth"], after_edit["auth"]),
      moved &&
        "Requests already sent to #{old_host} finish there; each attempt that starts after " <>
          "the change, a failover included, goes to #{new_host}.",
      before["label"] != after_edit["label"] &&
        "Its display name becomes #{display(after_edit["label"], id)}."
    ]
    |> Kernel.++(serving_consequences(before, after_edit))
    |> Kernel.++(ProviderPricing.consequences(before, after_edit))
    |> Kernel.++([reach_consequence(document, id)])
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  # How requests are sent, and which models are served.
  defp serving_consequences(before, after_edit),
    do: [
      wire_consequence(before, after_edit),
      before["models"] != after_edit["models"] && models_consequence(after_edit),
      selection_consequence(before["subscription"], after_edit["subscription"])
    ]

  # The wire format and path a request is sent with.
  defp wire_consequence(before, after_edit) do
    fields = ~w(provider dialect api_prefix transport_provider)

    if Map.take(before, fields) != Map.take(after_edit, fields),
      do:
        "Each attempt that starts after the change is sent as #{wire(after_edit)} " <>
          "instead of #{wire(before)}."
  end

  defp wire(backend) do
    [
      "provider #{backend["provider"] || "none"}",
      "format #{backend["dialect"] || "provider-native"}",
      backend["api_prefix"] && "path prefix #{backend["api_prefix"]}",
      backend["transport_provider"] && "encoder #{backend["transport_provider"]}"
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(", ")
  end

  defp selection_consequence(%{"model_selection" => same}, %{"model_selection" => same}), do: nil

  defp selection_consequence(%{}, %{"model_selection" => "selected"}),
    do: "It serves only its listed models; models account discovery finds later are not added."

  defp selection_consequence(_before, %{"model_selection" => "all"} = policy),
    do: models_consequence(%{"subscription" => policy})

  defp selection_consequence(_before, _after_edit), do: nil

  defp credential_change(%{"secret" => name}, after_auth) when after_auth != %{"secret" => name},
    do: "The stored credential #{name} is no longer sent."

  defp credential_change(%{"env" => var}, _after_auth),
    do: "The key in the environment variable #{var} is no longer sent."

  defp credential_change(_auth, _after_auth), do: nil

  defp display(label, id) when label in [nil, ""], do: id
  defp display(label, _id), do: label

  defp reach_consequence(document, id) do
    case profiles_using(document, id) do
      [] ->
        "No routing profile lists #{id}; only requests that name one of its models directly reach it."

      names ->
        rows = Tree.rows()
        keys = names |> Enum.flat_map(&Tree.reach(rows, &1).keys) |> Enum.uniq_by(& &1.id)

        "Routing profiles that list #{id}: #{Enum.join(names, ", ")}. " <>
          "Active keys that get one of them as their default now: " <> key_count(keys) <> "."
    end
  end

  defp key_count(keys) do
    projects = keys |> Enum.map(& &1.project_id) |> Enum.uniq() |> length()
    "#{length(keys)}, in #{projects} #{if projects == 1, do: "project", else: "projects"}"
  end

  @doc """
  Names of the routing profiles and aliases in `document` whose targets or
  fallbacks name backend `id`, in document order.
  """
  @spec profiles_using(document :: map(), id :: String.t()) :: [String.t()]
  def profiles_using(document, id) do
    for route <- routes(document), id in route_backends(route), uniq: true, do: route["name"]
  end

  defp routes(document),
    do: Enum.flat_map(~w(aliases intents), &(Map.get(document, &1) || []))

  defp route_backends(route) do
    fallbacks = Map.values(route["fallbacks"] || %{})
    Enum.map((route["targets"] || []) ++ fallbacks, & &1["backend"])
  end

  # ── Backend lifecycle ──

  @doc "The lifecycle of backend `id` in `document`: ready, draining or disabled; nil when absent."
  @spec lifecycle(document :: map(), id :: String.t()) :: String.t() | nil
  def lifecycle(document, id) do
    case find_backend(document, id) do
      nil -> nil
      backend -> backend["lifecycle"] || "ready"
    end
  end

  @doc """
  Checks moving backend `id` to `lifecycle` as `change_lifecycle/4` would,
  without writing, and returns the document it leaves. A backend already in
  that state is refused.
  """
  @spec check_lifecycle(document :: map(), id :: String.t(), lifecycle :: String.t()) ::
          {:ok, map()} | {:error, term()}
  def check_lifecycle(document, id, lifecycle) do
    with :ok <- known_lifecycle(lifecycle),
         {:ok, _backend} <- existing_backend(document, id),
         :ok <- lifecycle_moves(document, id, lifecycle),
         {:ok, proposal} <- GatewayEditor.backend_lifecycle(document, {id, lifecycle}),
         :ok <- ManagedPolicy.setting_value_write(@topology, proposal) do
      {:ok, proposal}
    end
  end

  @doc """
  Moves backend `id` to `lifecycle` as `scope`
  (`Connections.change_backend_lifecycle/4`), refusing as `:stale_revision`
  when its lifecycle under the topology lock is no longer `expected`. Only
  the lifecycle is fenced: routes and other backends may change meanwhile.
  Logged in the topology's setting history, its source through
  `Ixway.Changes.source/1`.

  A change that leaves a routing profile with no ready target is not
  refused (see the moduledoc); `lifecycle_consequences/3` warns about it.
  """
  @spec change_lifecycle(
          scope :: Ixway.Accounts.Scope.t() | nil,
          id :: String.t(),
          lifecycle :: String.t(),
          expected :: String.t()
        ) :: {:ok, map()} | {:error, term()}
  def change_lifecycle(scope, id, lifecycle, expected) do
    with :ok <- known_lifecycle(lifecycle) do
      Access.with_authority(scope, authority(scope), nil, fn ->
        Connections.change_backend_lifecycle(
          id,
          lifecycle,
          actor_id(scope),
          &lifecycle_fence(&1, id, expected)
        )
      end)
    end
  end

  defp lifecycle_fence(document, id, expected) do
    case lifecycle(document, id) do
      nil -> existing_backend(document, id)
      ^expected -> :ok
      _moved -> {:error, :stale_revision}
    end
  end

  defp known_lifecycle(lifecycle) when lifecycle in @lifecycles, do: :ok
  defp known_lifecycle(_lifecycle), do: {:error, "Choose ready, draining or disabled."}

  defp lifecycle_moves(document, id, lifecycle) do
    if lifecycle(document, id) == lifecycle,
      do: {:error, "#{id} is already #{lifecycle}."},
      else: :ok
  end

  @doc """
  What moving backend `id` to `lifecycle` does, in sentences the page and
  the plan share, from `document` as it stands before the change.

  A routing profile left with no ready target, fallbacks included, leads
  the list as a warning: the router refuses its requests with no route
  (`Ixway.Gateway.Router.deployment_exclusion/3` excludes every target that
  is not ready, fallbacks too), it does not fall back elsewhere. The warning
  names the organization, team or project defaults that use the profile and
  counts the active keys that get it as their default.
  """
  @spec lifecycle_consequences(document :: map(), id :: String.t(), lifecycle :: String.t()) ::
          [String.t()]
  def lifecycle_consequences(document, id, lifecycle) do
    after_change =
      case GatewayEditor.backend_lifecycle(document, {id, lifecycle}) do
        {:ok, proposal} -> proposal
        {:error, _reason} -> document
      end

    using = profiles_using(document, id)
    {stranded, kept} = Enum.split_with(using, &stranded?(after_change, &1))
    rows = if stranded == [], do: [], else: Tree.rows()

    Enum.map(stranded, &stranded_warning(&1, rows)) ++
      Enum.filter(
        [
          lifecycle_meaning(id, lifecycle),
          kept_consequence(kept, lifecycle),
          using == [] &&
            "No routing profile lists #{id}; only requests that name one of its models directly are affected."
        ],
        &is_binary/1
      )
  end

  defp lifecycle_meaning(id, "draining"),
    do:
      "#{id} takes no new requests or queued dispatches; requests and streams already " <>
        "running on it finish. Nothing is unloaded or stopped, and Resume makes it ready again."

  defp lifecycle_meaning(id, "disabled"),
    do:
      "#{id} takes no new requests or queued dispatches, as when draining, and leaves the " <>
        "readiness and capacity checks. Requests already running on it are not cut off. " <>
        "Its routes and credential are kept, and Resume makes it ready again."

  defp lifecycle_meaning(id, "ready"),
    do:
      "#{id} accepts new requests again, from the routing profiles that list it and from " <>
        "requests that name its models."

  defp kept_consequence([], _lifecycle), do: nil

  defp kept_consequence(names, "ready"),
    do: "Routing profiles that list it and can send to it again: #{Enum.join(names, ", ")}."

  defp kept_consequence(names, _lifecycle),
    do:
      "Routing profiles that keep another ready target, where their requests go instead: " <>
        "#{Enum.join(names, ", ")}."

  defp stranded?(document, name) do
    case Enum.find(routes(document), &(&1["name"] == name)) do
      nil -> false
      route -> Enum.all?(route_backends(route), &(lifecycle(document, &1) != "ready"))
    end
  end

  defp stranded_warning(name, rows) do
    reach = Tree.reach(rows, name)

    defaults =
      case reach.levels do
        [] -> ""
        levels -> " It is the default of " <> Enum.map_join(levels, ", ", &level_text/1) <> "."
      end

    "Warning: routing profile #{name} has no ready target left, fallbacks included. " <>
      "Its requests are refused with no route until a target is ready again." <>
      defaults <>
      " Active keys that get it as their default now: " <> key_count(reach.keys) <> "."
  end

  defp level_text(%{kind: kind, name: name}), do: "the #{kind} #{name}"

  # ── Models ──

  @doc """
  One model's state in `document`: enabled, quality class, capabilities,
  deployment facts, settings and whether a catalogue description is kept.
  The backend's own list decides enabled; a backend with no list follows its
  catalogue. Nil when the backend does not exist.
  """
  @spec model_state(document :: map(), backend :: String.t(), model :: String.t()) ::
          map() | nil
  def model_state(document, backend_id, model) do
    with %{} = config <- find_backend(document, backend_id) do
      declared = find_row(document["declared_capabilities"], backend_id, model)
      profile = get_in(config, ["model_profiles", model]) || %{}
      settings = get_in(config, ["model_settings", model]) || %{}
      card = find_row(document["model_cards"], backend_id, model)

      %{
        "enabled" => enabled?(config, model),
        "class" => class_of(declared),
        "capabilities" => capabilities_of(declared, config, model),
        "profile" => Map.new(@profile_fields, &{&1, text(profile[&1])}),
        "settings" => Map.new(@setting_fields, &{&1, text(settings[&1])}),
        "model_card" => is_map(card) and is_map(card["card"])
      }
    end
  end

  @doc """
  The review revision of one model on one backend: what a staged change to
  it, or a plan enabling it, was reviewed against. It covers the backend's
  connection (not its label or model list) and the model's own facts,
  settings and state.
  """
  @spec model_review_revision(document :: map(), backend :: String.t(), model :: String.t()) ::
          String.t()
  def model_review_revision(document, backend_id, model) do
    config = find_backend(document, backend_id) || %{}

    Contract.digest({
      Map.drop(config, ["label", "models", "model_profiles", "model_settings"]),
      get_in(config, ["model_profiles", model]),
      get_in(config, ["model_settings", model]),
      model_state(document, backend_id, model)
    })
  end

  @doc """
  What a model change does, for a page's review entry and a plan's
  description. `changes` carries only the fields it changes; `before` is
  `model_state/3`.
  """
  @spec model_consequences(changes :: map(), before :: map()) :: [String.t()]
  def model_consequences(changes, before) do
    settings = changes["settings"] || %{}

    Enum.reject(
      [
        changes["enabled"] == false &&
          "Requests for this model on this provider stop; routing profiles that list it skip it.",
        (changes["enabled"] == true and not before["enabled"]) && @enabled_consequence,
        Map.has_key?(changes, "class") &&
          "Routing profiles with a minimum quality read the new class at once.",
        Map.has_key?(settings, "max_in_flight") &&
          "At the cap, requests for this model go to the next model in their routing profile; with none, they are still sent.",
        Enum.any?(~w(reasoning_effort thinking thinking_budget), &Map.has_key?(settings, &1)) &&
          "Requests that set no reasoning control of their own get the default from their next attempt."
      ],
      &(&1 in [nil, false])
    )
  end

  @doc """
  Writes one model's staged change as `scope`, refusing when the model's
  `model_review_revision/3` under the topology lock is no longer `revision`.
  """
  @spec save_model_change(
          scope :: Ixway.Accounts.Scope.t() | nil,
          backend :: String.t(),
          model :: String.t(),
          changes :: map(),
          revision :: String.t()
        ) :: {:ok, map()} | {:error, term()}
  def save_model_change(scope, backend_id, model, changes, revision) do
    Access.with_authority(scope, authority(scope), nil, fn ->
      Connections.save_model_specs(
        [Map.merge(changes, %{"backend" => backend_id, "model" => model})],
        actor_id(scope),
        &model_fence(&1, backend_id, %{model => revision})
      )
    end)
  end

  @doc """
  The catalogue models `backend` could enable: those its provider lists in
  the bundled catalogue that it does not serve now. This reads no provider;
  live discovery needs authority a plan's token cannot hold.
  """
  @spec enable_candidates(document :: map(), backend :: String.t()) ::
          {:ok, [String.t()]} | {:error, String.t()}
  def enable_candidates(document, backend_id) do
    case find_backend(document, backend_id) do
      nil ->
        {:error, "No provider has the ID #{backend_id}."}

      config ->
        {:ok, Enum.reject(catalogue_models(config), &enabled?(config, &1))}
    end
  end

  @doc """
  Checks enabling `models` on `backend` and returns each model's review
  revision, the fence `enable_models/4` takes. Each must be an exact catalogue
  model the backend does not serve yet.
  """
  @spec check_enable(document :: map(), backend :: String.t(), models :: [String.t()]) ::
          {:ok, %{String.t() => String.t()}} | {:error, String.t()}
  def check_enable(document, backend_id, models) do
    with {:ok, candidates} <- enable_candidates(document, backend_id),
         :ok <- enableable(document, backend_id, models, candidates) do
      {:ok, Map.new(models, &{&1, model_review_revision(document, backend_id, &1)})}
    end
  end

  defp enableable(document, backend_id, models, candidates) do
    problem =
      Enum.find_value(models, fn model ->
        cond do
          String.contains?(model, "*") ->
            "Name exact model IDs, not a wildcard (#{model})."

          model_state(document, backend_id, model)["enabled"] ->
            "#{model} is already enabled on #{backend_id}."

          model not in candidates ->
            "#{model} is not in #{backend_id}'s provider catalogue."

          true ->
            nil
        end
      end)

    if problem, do: {:error, problem}, else: :ok
  end

  @doc """
  The staged model changes that enable `models` on `backend`, declaring
  quality class `class` for each when given (nil keeps any declaration).
  """
  @spec enable_specs(backend :: String.t(), models :: [String.t()], class :: String.t() | nil) ::
          [map()]
  def enable_specs(backend_id, models, class) do
    Enum.map(models, fn model ->
      spec = %{"backend" => backend_id, "model" => model, "enabled" => true}
      if class, do: Map.put(spec, "class", class), else: spec
    end)
  end

  @doc """
  Enables catalogue `models` on `backend` as `scope`, in one topology
  revision. `fence` maps each model to the review revision it was checked
  against (`check_enable/3`); a model whose revision moved is refused as
  `:stale_revision`. `opts[:class]` declares a quality class for each, so a
  routing profile can list it.
  """
  @spec enable_models(
          scope :: Ixway.Accounts.Scope.t() | nil,
          backend :: String.t(),
          models :: [String.t()],
          fence :: %{String.t() => String.t()},
          opts :: keyword()
        ) :: {:ok, map()} | {:error, term()}
  def enable_models(scope, backend_id, models, fence, opts \\ [])

  def enable_models(scope, backend_id, [_ | _] = models, fence, opts) when is_map(fence) do
    Access.with_authority(scope, authority(scope), nil, fn ->
      Connections.save_model_specs(
        enable_specs(backend_id, models, Keyword.get(opts, :class)),
        actor_id(scope),
        &enable_fence(&1, backend_id, models, fence)
      )
    end)
  end

  def enable_models(_scope, _backend, _models, _fence, _opts),
    do: {:error, "Name at least one model."}

  # Every model needs its own pinned revision; one the fence omits is stale.
  defp enable_fence(document, backend_id, models, fence) do
    with :ok <- model_fence(document, backend_id, Map.new(models, &{&1, fence[&1]})),
         {:ok, candidates} <- enable_candidates(document, backend_id),
         do: enableable(document, backend_id, models, candidates)
  end

  defp model_fence(document, backend_id, revisions) do
    cond do
      is_nil(find_backend(document, backend_id)) ->
        {:error, "#{backend_id} no longer exists. Discard this change and reload."}

      Enum.all?(revisions, fn {model, revision} ->
        model_review_revision(document, backend_id, model) == revision
      end) ->
        :ok

      true ->
        {:error, :stale_revision}
    end
  end

  defp find_backend(document, backend_id),
    do: Enum.find(document["backends"] || [], &(&1["id"] == backend_id))

  defp find_row(rows, backend_id, model),
    do: Enum.find(rows || [], &(&1["backend"] == backend_id and &1["model"] == model))

  defp class_of(%{"class" => class}) when is_binary(class), do: class
  defp class_of(_declared), do: ""

  defp capabilities_of(%{} = declared, _config, _model), do: declared["capabilities"] || []
  defp capabilities_of(nil, config, model), do: suggestion(config, model).capabilities

  defp enabled?(config, model) do
    case config["models"] do
      [_ | _] = listed ->
        model in listed

      _follows_catalogue ->
        runtime = GatewayConfig.to_runtime!(%{"backends" => [config]})
        runtime[:backends] |> hd() |> Backend.from_config!() |> Backend.serves?(model)
    end
  rescue
    # A document the validator would refuse still renders its rows.
    _invalid -> model in (config["models"] || [])
  end

  # What the backend's provider lists in the bundled catalogue, whatever the
  # backend's own list says.
  defp catalogue_models(config) do
    config
    |> Map.put("models", [])
    |> GatewayConfig.runtime_backend!()
    |> Backend.from_config!()
    |> Backend.provider_catalogue()
    |> Enum.sort()
  rescue
    ArgumentError -> []
  end

  defp suggestion(config, model),
    do:
      ModelDiscovery.suggestion(
        %{provider: config["provider"], base_url: config["base_url"]},
        model
      )

  defp actor_id(%{user: %{id: id}}), do: id
  defp actor_id(_scope), do: nil

  defp text(nil), do: ""
  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(value) when is_float(value), do: :erlang.float_to_binary(value, [:short])
  defp text(value), do: to_string(value)
end
