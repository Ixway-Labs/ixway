defmodule Ixway.Intelligence.Verification do
  @moduledoc """
  Explicit one-call compatibility checks for saved Intelligence connections.
  Only fixed synthetic examples reach the gateway, using its private selector,
  budget and settlement path. A successful check needs a correctly shaped
  response and a matching ledger row. Real feature traffic is read separately.
  """
  import Ecto.Query

  alias Ixway.{Access, Admin, Commands, ManagedPolicy, Repo}
  alias Ixway.Ask.SingleQuery
  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Key, Keys, Registry}
  alias Ixway.Gateway.Qualification.Authority
  alias Ixway.Gateway.Routing.Classifier.Forecast
  alias Ixway.Intelligence.{ConnectionCheck, Connections}
  alias Ixway.Intelligence.Verification.Client
  alias Ixway.Observe.Extract.{Prompt, Taxonomy}
  alias Ixway.Observe.RequestRecord
  alias Ixway.Operator.{Secret, Settings}
  alias Ixway.Routing.Intelligence.Config

  @features ~w(ask ask_query labeling routing)
  @role "intelligence_check"
  @claim_seconds 120
  @max_tokens 1_024

  @doc "Returns the visible configuration revision that a compatibility check must still match."
  @spec revision(scope :: term(), name :: String.t()) :: String.t() | nil
  def revision(scope, name) do
    with :ok <- authorized(scope),
         {:ok, source} <- source(name),
         do: source.revision,
         else: (_ -> nil)
  end

  @doc "Checks for this source, including stale checks after the model, destination or credential changed."
  @spec latest(scope :: term(), name :: String.t()) :: map()
  def latest(scope, name) do
    with :ok <- authorized(scope), true <- Map.has_key?(Connections.list(), name) do
      current = revision(scope, name)

      Repo.all(from c in ConnectionCheck, where: c.source == ^name)
      |> Map.new(fn check -> {check.feature, present(check, current)} end)
    else
      _ -> %{}
    end
  end

  @doc "Most recent successful real feature call on this connection in the reader's visible projects."
  @spec observed(scope :: term(), name :: String.t()) :: map() | nil
  def observed(scope, name) do
    with :ok <- authorized(scope), {:ok, source} <- source(name) do
      projects = Access.projects(scope, :aggregate_read)
      since = DateTime.add(DateTime.utc_now(), -7, :day)

      feature_keys =
        from k in Key,
          where: k.role in ~w(ask extraction classification routing),
          select: k.id

      Repo.one(
        from r in RequestRecord,
          where:
            r.virtual_key_id in subquery(feature_keys) and r.requested_model == ^source.selector and
              r.project_id in ^projects and
              r.request_class in ~w(ixway_ask ixway_extraction ixway_classification ixway_routing) and
              r.requested_at >= ^since and not r.interrupted and r.http_status >= 200 and
              r.http_status < 300,
          order_by: [desc: r.requested_at, desc: r.id],
          limit: 1,
          select: %{
            project_id: r.project_id,
            request_class: r.request_class,
            observed_at: r.requested_at
          }
      )
    else
      _ -> nil
    end
  end

  @doc "Rechecks source and project disclosure before delivering an asynchronous activity read."
  @spec visible_observation?(
          scope :: term(),
          name :: String.t(),
          revision :: term(),
          observation :: term()
        ) :: boolean()
  def visible_observation?(scope, name, revision, %{project_id: project})
      when is_binary(revision) and is_binary(project) do
    revision(scope, name) == revision and project in Access.projects(scope, :aggregate_read)
  end

  def visible_observation?(_scope, _name, _revision, _observation), do: false

  @doc "Reports whether this installation has an active compatibility key for a current operator."
  @spec key_state(scope :: term()) :: :ready | :missing | :unavailable
  def key_state(scope) do
    with :ok <- authorized(scope), {:ok, _key} <- check_key() do
      :ready
    else
      {:error, :check_key_required} -> :missing
      _ -> :unavailable
    end
  end

  @doc "Prepares the compatibility key on reviewed Save, without dispatching inference."
  @spec prepare_key(scope :: term()) :: {:ok, :ready} | {:error, :unavailable | :forbidden}
  def prepare_key(scope) do
    Commands.run(
      scope,
      &(authorized(&1) == :ok),
      fn -> prepare_reviewed_key(scope) end,
      fn -> {:error, :forbidden} end,
      %{action: :credential_issue, resource: @role}
    )
  end

  @doc "Runs one operator-requested check, fencing configuration changes before dispatch and disclosure."
  @spec run(
          scope :: term(),
          name :: String.t(),
          model :: String.t(),
          feature :: String.t(),
          revision :: String.t()
        ) :: {:ok, map()} | {:error, atom()}
  def run(scope, name, model, feature, revision) when feature in @features do
    with :ok <- outside_transaction(),
         :ok <- authorized(scope),
         {:ok, source} <- checked_source(name, model, revision),
         {:ok, key} <- check_key(),
         {:ok, claim} <- claim(scope, source, feature) do
      transport = Application.get_env(:ixway, __MODULE__, []) |> Keyword.get(:client, Client)
      run_claim(scope, source, key, claim, &transport.request/2)
    end
  end

  def run(_scope, _name, _model, _feature, _revision), do: {:error, :unsupported}

  defp outside_transaction do
    if Repo.in_transaction?(), do: {:error, :unavailable}, else: :ok
  end

  defp authorized(scope) do
    with false <- ManagedPolicy.managed?(),
         :ok <- Access.authorize(scope, :configure_intelligence),
         do: Access.authorize(scope, :operator_manage),
         else: (_ -> {:error, :forbidden})
  end

  defp source(name) when is_binary(name) do
    entries = Settings.current_resolution(Connections.setting()).value

    with %{"model" => model} = entry <- Map.get(entries, name),
         selector when is_binary(selector) <- Connections.selector(name, entry),
         {:ok, target} <- Connections.target(selector, @role),
         {:ok, backend} <- Registry.dispatch_backend(target.backend) do
      revision = Config.fingerprint({selector, credential_versions(backend)})
      {:ok, %{name: name, model: model, revision: revision, selector: selector, target: target}}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp source(_name), do: {:error, :unavailable}

  # Ciphertext nonces change on every vault write, including two changes in
  # the same second. No secret bytes or credential names enter the receipt.
  defp credential_versions(backend) do
    names =
      [backend.auth | Enum.map(backend.credentials, & &1.auth)]
      |> Enum.flat_map(fn
        {_scheme, {:secret, name}} -> [name]
        _other -> []
      end)

    if names == [],
      do: [],
      else:
        Repo.all(
          from s in Secret, where: s.name in ^names, order_by: s.name, select: {s.name, s.nonce}
        )
  end

  defp checked_source(name, model, revision) do
    case source(name) do
      {:ok, %{revision: ^revision, model: ^model}} = found -> found
      _ -> {:error, :stale}
    end
  end

  defp check_key do
    case Keys.key_for_role(@role) do
      {:ok, key} ->
        {:ok, key}

      :error ->
        if Repo.exists?(from k in Key, where: k.role == @role),
          do: {:error, :unavailable},
          else: {:error, :check_key_required}

      _refreshing ->
        {:error, :unavailable}
    end
  end

  # The command holds the same authority lock as key issuance and revocation.
  # Consult durable authority here: another Save can have committed while its
  # cache publication is still pending. A withdrawn role requires key management.
  defp prepare_reviewed_key(scope) do
    case Repo.all(from k in Key, where: k.role == @role, select: k.id) do
      [] -> mint_key(scope)
      ids -> existing_key(ids)
    end
  end

  defp existing_key(ids) do
    {rows, _started} = Keys.load_projection(ids, lock: false)

    if Enum.any?(rows, fn {key, allowed} -> allowed and Key.bounded_check?(key) end),
      do: {:ok, :ready},
      else: {:error, :unavailable}
  end

  defp mint_key(scope) do
    project_id = Project.default_id()

    ceiling =
      Repo.one(from p in Project, where: p.id == ^project_id, select: p.credential_rpm_limit)

    case Admin.create_key(scope, %{
           name: "ixway-intelligence-check",
           role: @role,
           raw_capture: false,
           rpm_limit: Key.check_rpm_limit(ceiling)
         }) do
      {:ok, _key, _discarded_token} -> {:ok, :ready}
      _ -> {:error, :unavailable}
    end
  end

  defp claim(scope, source, feature) do
    Repo.transact(fn ->
      Access.lock!()

      with :ok <- authorized(scope),
           {:ok, _} <- checked_source(source.name, source.model, source.revision),
           {:ok, origin} <- runtime_origin() do
        claim_row(source, feature, origin)
      end
    end)
  end

  defp runtime_origin do
    case Authority.runtime_id() do
      id when is_binary(id) -> {:ok, id}
      nil -> {:error, :unavailable}
    end
  end

  defp claim_row(source, feature, origin) do
    check = Repo.get_by(ConnectionCheck, source: source.name, feature: feature)
    now = DateTime.utc_now()

    if recent?(check, source.revision, now) do
      {:error, :in_progress}
    else
      row = %ConnectionCheck{
        source: source.name,
        feature: feature,
        runtime_id: origin,
        revision: source.revision,
        attempt_id: Ecto.UUID.generate(),
        state: "pending",
        reason: "pending",
        checked_at: now
      }

      Repo.insert(row,
        conflict_target: [:source, :feature],
        on_conflict:
          {:replace, [:revision, :runtime_id, :attempt_id, :state, :reason, :checked_at]}
      )
    end
  end

  defp recent?(nil, _revision, _now), do: false

  defp recent?(%{state: "pending", checked_at: at}, _revision, now),
    do: DateTime.diff(now, at) < @claim_seconds

  defp recent?(%{revision: version, checked_at: at, runtime_id: origin}, version, now),
    do: origin == Authority.runtime_id() and DateTime.diff(now, at) < 2

  defp recent?(_old, _revision, _now), do: false

  defp run_claim(scope, source, key, claim, dispatch) do
    result =
      with :ok <- authorized(scope),
           {:ok, _} <- checked_source(source.name, source.model, source.revision),
           body =
             Map.merge(
               %{model: source.selector, max_tokens: @max_tokens, stream: false},
               sample(claim.feature)
             ),
           {:ok, response} <- dispatch.(body, session(claim)),
           {:ok, message} <- message(response),
           :ok <- validate(claim.feature, message),
           do: settled(response, source, key, claim)

    {state, reason} = classify(result)
    now = DateTime.utc_now()

    {count, _} =
      Repo.update_all(
        from(c in ConnectionCheck,
          where:
            c.source == ^claim.source and
              c.feature == ^claim.feature and c.attempt_id == ^claim.attempt_id
        ),
        set: [state: state, reason: reason, checked_at: now]
      )

    with :ok <- authorized(scope),
         {:ok, _} <- checked_source(source.name, source.model, source.revision),
         true <- count == 1 do
      {:ok, present(%{claim | state: state, reason: reason, checked_at: now}, source.revision)}
    else
      false -> {:error, :stale}
      error -> error
    end
  end

  defp session(claim), do: "ixway-intelligence-check:" <> claim.attempt_id

  defp sample("labeling") do
    %{
      messages: [
        %{role: "system", content: Prompt.instructions()},
        %{
          role: "user",
          content:
            "## user\nWrite a test for adding two integers.\n## result\nA passing test was added."
        }
      ]
    }
  end

  defp sample("ask_query") do
    %{
      messages: [
        %{
          role: "user",
          content:
            ~s(Generate a JSON query to count projects using the from field and an aggregate array with {"count":true}. Return just the object.)
        }
      ]
    }
  end

  defp sample("routing") do
    %{
      messages: [
        %{
          role: "user",
          content:
            ~s(Forecast the probability that a small model can answer "What is 5 + 7?" correctly. Return just one JSON object, for example {"p_solve":0.95,"crux":"Basic integer arithmetic."}. The p_solve value must be a number between 0 and 1.)
        }
      ]
    }
  end

  defp sample("ask") do
    tool = %{
      name: "read_sample",
      description: "Read a fictional record.",
      parameters: %{
        type: "object",
        properties: %{id: %{type: "string", enum: ["sample"]}},
        required: ["id"]
      }
    }

    %{
      messages: [%{role: "user", content: "Call read_sample with id sample."}],
      tools: [%{type: "function", function: tool}]
    }
  end

  defp message(%{status: 200, private: %{oversized: true}}), do: {:error, :response_too_large}

  defp message(%{status: 200, body: body}) do
    case Jason.decode(IO.iodata_to_binary(body)) do
      {:ok, %{"choices" => [%{"finish_reason" => "length"} | _]}} -> {:error, :token_limit}
      {:ok, %{"choices" => [%{"message" => message} | _]}} when is_map(message) -> {:ok, message}
      _ -> {:error, :contract_failed}
    end
  end

  defp message(%{status: status}) when status in [401, 403], do: {:error, :refused}
  defp message(%{status: status}) when status in [408, 504], do: {:error, :timeout}
  defp message(_), do: {:error, :endpoint_failed}

  @doc false
  @spec validate(feature :: String.t(), message :: map()) :: :ok | {:error, :contract_failed}
  def validate("labeling", %{"content" => text}) do
    with {:ok, %{"summary" => summary, "activity" => act, "domain" => domain}} <-
           Prompt.parse(text),
         true <- is_binary(summary) and String.trim(summary) != "",
         true <- act in Taxonomy.activity_names() and domain in Taxonomy.domain_names(),
         do: :ok,
         else: (_ -> {:error, :contract_failed})
  end

  def validate("ask_query", %{"content" => text}) when is_binary(text) do
    case SingleQuery.parse_reply(text) do
      {:ok, %{"from" => "projects", "aggregate" => [%{"count" => true}]}, _spec} -> :ok
      _ -> {:error, :contract_failed}
    end
  end

  def validate("routing", %{"content" => text}) do
    case Forecast.decode(text) do
      {:ok, _forecast} -> :ok
      _ -> {:error, :contract_failed}
    end
  end

  def validate("ask", %{
        "tool_calls" => [
          %{
            "type" => "function",
            "function" => %{"name" => "read_sample", "arguments" => arguments}
          }
        ]
      })
      when is_binary(arguments) do
    if Jason.decode(arguments) == {:ok, %{"id" => "sample"}},
      do: :ok,
      else: {:error, :contract_failed}
  end

  def validate(_feature, _message), do: {:error, :contract_failed}

  defp settled(response, source, key, claim) do
    expected_session = session(claim)

    with [id] <- Req.Response.get_header(response, "x-ixway-request-id"),
         {:ok, _} <- Ecto.UUID.cast(id),
         %RequestRecord{} = row <- await_record(id, [25, 75, 150, 250, 500, 1_000, 2_000]),
         true <-
           row.virtual_key_id == key.id and row.request_class == "ixway_qualification" and
             row.http_status == 200 and not row.interrupted and row.session_id == expected_session and
             row.backend_id == source.target.backend and row.resolved_model == source.model do
      :ok
    else
      _ -> {:error, :settlement_unconfirmed}
    end
  end

  # The gateway streams independently of settlement. Only this request's
  # persisted row is evidence. A busy writer cannot stall the settings UI.
  defp await_record(id, delays) do
    case {Repo.get(RequestRecord, id), delays} do
      {nil, [ms | remaining]} ->
        Process.sleep(ms)
        await_record(id, remaining)

      {row, _} ->
        row
    end
  end

  defp classify(:ok), do: {"passed", "contract_passed"}

  defp classify({:error, %Req.TransportError{reason: :timeout}}), do: {"failed", "timeout"}

  defp classify({:error, reason})
       when reason in [
              :response_too_large,
              :token_limit,
              :timeout,
              :contract_failed,
              :refused,
              :stale,
              :forbidden,
              :settlement_unconfirmed
            ],
       do: {"failed", Atom.to_string(reason)}

  defp classify(_error), do: {"failed", "endpoint_failed"}

  defp present(check, revision), do: present(check, revision, Authority.runtime_id())

  defp present(%{revision: previous} = check, current, _local) when previous != current,
    do: %{
      state: :stale,
      detail: "Connection changed since this check.",
      checked_at: check.checked_at
    }

  defp present(%{runtime_id: origin} = check, _revision, local)
       when origin != local or is_nil(local),
       do: %{
         state: :stale,
         detail:
           "The last check ran on another Ixway node or before this node restarted. Run a check here to verify this node.",
         checked_at: check.checked_at
       }

  defp present(%{state: "pending", checked_at: at} = check, current, _local) do
    if recent?(check, current, DateTime.utc_now()) do
      %{state: :pending, detail: detail("pending", check.feature), checked_at: at}
    else
      %{
        state: :failed,
        detail: "This check ended without a recorded result. Run it again.",
        checked_at: at
      }
    end
  end

  defp present(check, _revision, _local) do
    %{
      state: state(check.state),
      detail: detail(check.reason, check.feature),
      checked_at: check.checked_at
    }
  end

  defp state("passed"), do: :passed
  defp state("failed"), do: :failed

  defp detail("contract_passed", "ask_query"),
    do:
      "Checked from this Ixway node. The model returned a valid query for the synthetic question."

  defp detail("contract_passed", "ask"),
    do:
      "Checked from this Ixway node. The model requested the expected tool with valid arguments."

  defp detail("contract_passed", "labeling"),
    do: "Checked from this Ixway node. The model returned a summary and valid categories."

  defp detail("contract_passed", "routing"),
    do: "Checked from this Ixway node. The model returned a valid classifier forecast."

  defp detail("token_limit", _),
    do:
      "The synthetic check reached its 1,024-token limit before the reply was complete. Reasoning can consume this allowance. Try a model that produces shorter replies."

  defp detail("timeout", _),
    do:
      "The request timed out. For a self-hosted engine, load the model and retry. Check the engine and gateway timeouts."

  defp detail("contract_failed", "routing"),
    do:
      "The model replied without a valid forecast. The classifier needs a JSON object with a numeric p_solve from 0 to 1."

  defp detail("contract_failed", _),
    do: "The model replied, but its answer did not satisfy this feature’s contract."

  defp detail("settlement_unconfirmed", _),
    do: "The model replied. The matching gateway receipt could not be confirmed."

  defp detail("refused", _),
    do: "The gateway or provider refused the request. Check access and credentials."

  defp detail("pending", _), do: "A check was admitted. Its outcome has not been recorded."
  defp detail("response_too_large", _), do: "The reply exceeded the check’s size limit."
  defp detail("stale", _), do: "The connection changed before dispatch."
  defp detail("forbidden", _), do: "Authority changed before dispatch."

  defp detail(_other, _),
    do: "The endpoint check failed. Check the model, address and network from this node."
end
