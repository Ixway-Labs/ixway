defmodule Ixway.Admin.Operations.HarnessBundleCreate do
  @moduledoc """
  Create a harness bundle: an inference key with a required budget and expiry,
  a telemetry credential, and the client configuration that uses them.

  Tier 2 (ADR-0281 table: "create a key or harness bundle"). See
  `Ixway.Admin.Operation`.

  It is the Connect-a-harness page's writer, `Ixway.Harness.create_bundle/3`,
  which re-checks `credential_issue` on the project with assurance. The plan
  passes the key's budget, expiry and raw capture as that writer's limits, so
  the same rules as `key.create` hold: a budget above zero, an expiry of at
  most 90 days and within the project's credential lifetime, and capture as
  New key capture gives it (`KeyCreate.capture/1`), pinned in the fence. The telemetry credential expires with the key. The change log
  records the key as `Ixway.Gateway.Keys.record_created/3` does for the page,
  marked `"mcp"` with the plan through `Ixway.Commands.with_origin/2`.

  The `ixk_` key, the `ixt_` telemetry token and the configuration that
  embeds them are returned only as the apply result's `reveal`, which the
  approval page shows once. None is in a summary, description or outcome.

  The configuration points the harness at this gateway's own public URL. The
  harness never names it: a harness that could would choose where the new
  key is sent. The core cannot ask the web endpoint for it (`core -> web` is
  forbidden by `.reach.exs`), so the approval page passes it to
  `Ixway.Admin.Plans.approve/4`, and `apply/3` reads it from the running
  plan's origin (`Ixway.Commands.origin/0`).

  The fence pins both names as free and the project's credential policy
  (`Ixway.Admin.Operations.KeyCreate.policy_digest/1`). A project that a
  `project.create` earlier in the same plan creates is accepted as
  `key.create` accepts it (`KeyCreate.target_project/3`, `project_fence/1`).
  """
  @behaviour Ixway.Admin.Operation

  import Ecto.Query

  alias Ixway.{Access, Commands, Harness, Repo}
  alias Ixway.Admin.Operations.KeyCreate
  alias Ixway.Execution.{Credential, Project}
  alias Ixway.Gateway.Key

  @name ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,99}\z/
  @dialects %{
    "anthropic" => "Claude Code (Anthropic Messages)",
    "openai_chat" => "an OpenAI-compatible client (Chat Completions)",
    "responses" => "Codex (OpenAI Responses)"
  }
  @logins ~w(gateway client)
  @fields ~w(name project_id project budget_usd budget_window expires_in_days dialect login model raw_capture)

  @impl true
  def kind, do: "harness.bundle.create"

  @impl true
  def tier, do: 2

  @impl true
  def summary,
    do:
      "Connect a harness (Claude Code, Codex, an OpenAI-compatible client): an inference key " <>
        "with a required budget and expiry, a telemetry credential and the client " <>
        "configuration. Raw capture follows the instance's New key capture setting unless " <>
        "raw_capture chooses. Both credentials are shown once on the approval page, never to " <>
        "the harness."

  @impl true
  def input_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["name", "dialect", "budget_usd", "expires_in_days"],
      "properties" => %{
        "name" => %{
          "type" => "string",
          "maxLength" => 100,
          "description" =>
            "Bundle name: letters, digits, '.', '_' or '-'. The key is <name>-model and the " <>
              "telemetry credential <name>-telemetry."
        },
        "project_id" => %{"type" => "string", "description" => "Project ID."},
        "project" => %{"type" => "string", "description" => "Project slug, instead of its ID."},
        "dialect" => %{
          "type" => "string",
          "enum" => Map.keys(@dialects),
          "description" =>
            "The harness's API: anthropic (Claude Code), responses (Codex), openai_chat " <>
              "(OpenAI-compatible SDKs)."
        },
        "login" => %{
          "type" => "string",
          "enum" => @logins,
          "description" =>
            "gateway (default): this gateway holds the provider key and model is required. " <>
              "client: the harness keeps its own provider login and names its own model."
        },
        "model" => %{
          "type" => "string",
          "description" => "With login gateway: a model this gateway offers for new keys."
        },
        "budget_usd" => %{
          "type" => "number",
          "exclusiveMinimum" => 0,
          "description" => "Spend budget in US dollars per window."
        },
        "budget_window" => %{
          "type" => "string",
          "enum" => ~w(daily weekly monthly),
          "description" => "Budget window. Defaults to the project's, or monthly."
        },
        "expires_in_days" => %{
          "type" => "integer",
          "minimum" => 1,
          "maximum" => 90,
          "description" => "Days until both credentials expire; within the project's lifetime."
        },
        "raw_capture" => KeyCreate.raw_capture_schema()
      }
    }
  end

  @impl true
  def cast(args) when is_map(args) do
    with :ok <- known_fields(args),
         {:ok, name} <- name(args["name"]),
         {:ok, dialect} <- dialect(args["dialect"]),
         {:ok, login} <- login(args["login"]),
         {:ok, model} <- model(args["model"], login),
         {:ok, limits} <- KeyCreate.cast_limits(args) do
      {:ok,
       limits
       |> Map.merge(%{
         "name" => name,
         "dialect" => dialect,
         "login" => login
       })
       |> then(&if(model, do: Map.put(&1, "model", model), else: &1))}
    end
  end

  def cast(_args), do: {:error, "Pass the bundle's fields as an object."}

  defp known_fields(args) do
    case Map.keys(args) -- @fields do
      [] ->
        :ok

      unknown ->
        if "base_url" in unknown,
          do:
            {:error,
             "A plan cannot choose where the bundle points; it always points at this gateway."},
          else: {:error, "Unknown field: #{Enum.join(Enum.sort(unknown), ", ")}."}
    end
  end

  defp name(name) when is_binary(name) do
    name = String.trim(name)

    if Regex.match?(@name, name),
      do: {:ok, name},
      else:
        {:error,
         "Give the bundle a name of at most 100 letters, digits, '.', '_' or '-', " <>
           "starting with a letter or digit."}
  end

  defp name(_name), do: {:error, "Give the bundle a name."}

  defp dialect(dialect) when is_map_key(@dialects, dialect), do: {:ok, dialect}

  defp dialect(_dialect),
    do:
      {:error,
       "dialect is anthropic (Claude Code), responses (Codex) or openai_chat (OpenAI-compatible)."}

  defp login(nil), do: {:ok, "gateway"}
  defp login(login) when login in @logins, do: {:ok, login}
  defp login(_login), do: {:error, "login is gateway or client."}

  defp model(nil, "gateway"),
    do: {:error, "Name the model: with login gateway, the bundle's key is for one model."}

  defp model(model, "gateway") when is_binary(model) and model != "", do: {:ok, model}
  defp model(nil, "client"), do: {:ok, nil}

  defp model(_model, "client"),
    do: {:error, "With login client the harness names its own model; omit model."}

  defp model(_model, _login), do: {:error, "Give model as a model ID."}

  @impl true
  def may_plan?(scope), do: Access.projects(scope, :credential_issue) != []

  @impl true
  def permitted?(scope, params), do: KeyCreate.credential_permitted?(scope, params)

  @impl true
  def describe(scope, params), do: describe(scope, params, [])

  @impl true
  def describe(scope, params, prior) do
    with {:ok, project} <- KeyCreate.target_project(scope, params, prior),
         :ok <- names_free(project, params["name"]),
         :ok <- offered(scope, project, params),
         {:ok, window} <- KeyCreate.policy_check(project, params),
         {:ok, capture} <- KeyCreate.capture(params) do
      {:ok,
       %{
         label: "Connect a harness",
         target: "harness bundle " <> params["name"],
         before: "—",
         after:
           Enum.join(
             [
               "#{params["name"]}-model and #{params["name"]}-telemetry",
               "project #{project.name}",
               Map.fetch!(@dialects, params["dialect"]),
               model_text(params),
               "points at this gateway",
               "$#{params["budget_usd"]} #{window}",
               "expires in #{days_text(params["expires_in_days"])}",
               "raw capture #{if capture, do: "on", else: "off"}"
             ],
             " · "
           ),
         consequences:
           KeyCreate.planned_consequence(project) ++
             consequences(project, params, window, capture),
         fence:
           project
           |> KeyCreate.project_fence()
           |> Map.merge(%{"names_free" => true, "raw_capture" => capture}),
         egress: []
       }}
    end
  end

  @impl true
  def apply(scope, params, %{"names_free" => true, "project_policy" => _digest} = pinned) do
    result =
      Repo.transact(fn ->
        with {:ok, project} <- KeyCreate.locked_project(params),
             :ok <- KeyCreate.project_fenced(project, pinned),
             :ok <- fence(project, params),
             {:ok, window} <- KeyCreate.policy_check(project, params),
             {:ok, capture} <- KeyCreate.capture_fenced(params, pinned),
             {:ok, base_url} <- gateway_url() do
          Harness.create_bundle(
            scope,
            attrs(project, params, base_url),
            limits(params, window, capture)
          )
        end
      end)

    case result do
      {:ok, bundle} ->
        {:ok,
         %{
           summary:
             "Created harness bundle #{bundle.name} in project #{bundle.project.name}: " <>
               "key #{bundle.model_key.name} and telemetry credential " <>
               "#{bundle.telemetry_credential.name}.",
           reveal: %{label: "Harness bundle #{bundle.name}", value: reveal(bundle)}
         }}

      {:error, reason} ->
        {:error, message(reason)}
    end
  end

  def apply(_scope, _params, _fence), do: {:error, :stale_revision}

  # Set by the approval page, never by the harness.
  defp gateway_url do
    case Commands.origin() do
      %{public_url: url} when is_binary(url) and url != "" ->
        {:ok, String.trim_trailing(url, "/")}

      _ ->
        {:error,
         "Approve this plan from Ixway's approval page, which supplies this gateway's address."}
    end
  end

  defp attrs(project, params, base_url) do
    %{
      name: params["name"],
      project_id: project.id,
      dialect: params["dialect"],
      login: params["login"],
      model: params["model"],
      base_url: base_url
    }
  end

  defp limits(params, window, capture) do
    [
      budget_usd: Decimal.new(params["budget_usd"]),
      budget_window: window,
      expires_at: DateTime.utc_now(:second) |> DateTime.add(params["expires_in_days"], :day),
      raw_capture: capture
    ]
  end

  # The bundle's one-time display: both credentials and the copy-ready lines
  # for its harness, which already embed them.
  defp reveal(bundle) do
    Enum.join(
      [
        "Inference key (#{bundle.model_key.name}): #{bundle.model_token}",
        "Telemetry token (#{bundle.telemetry_credential.name}): #{bundle.telemetry_token}",
        "",
        "# Harness configuration",
        String.trim_trailing(bundle.configuration[bundle.dialect]),
        "",
        telemetry_heading(bundle.dialect),
        String.trim_trailing(bundle.configuration[Harness.telemetry_key(bundle.dialect)])
      ],
      "\n"
    ) <> "\n"
  end

  # Claude Code's block is JSON, which cannot carry its own placement comment.
  defp telemetry_heading("anthropic"),
    do: "# Telemetry (Claude Code). " <> Harness.claude_code_telemetry_placement()

  defp telemetry_heading(_dialect), do: "# Telemetry"

  defp fence(project, params) do
    if names_free(project, params["name"]) == :ok, do: :ok, else: {:error, :stale_revision}
  end

  defp offered(_scope, _project, %{"login" => "client"}), do: :ok

  defp offered(scope, project, %{"dialect" => dialect, "model" => model} = params) do
    if Enum.any?(
         Harness.available_models(scope, project.id, dialect, params),
         &(&1["id"] == model)
       ),
       do: :ok,
       else:
         {:error,
          "#{model} is not offered for a new #{dialect} key here. Pick one this gateway serves " <>
            "with its own provider key, or use login client."}
  end

  # A project this plan creates (no id yet) holds no telemetry credential.
  defp names_free(%Project{id: nil}, name) do
    if Repo.exists?(from k in Key, where: k.name == ^"#{name}-model"),
      do: {:error, "A key named #{name}-model already exists."},
      else: :ok
  end

  defp names_free(project, name) do
    cond do
      Repo.exists?(from k in Key, where: k.name == ^"#{name}-model") ->
        {:error, "A key named #{name}-model already exists."}

      Repo.exists?(
        from c in Credential,
          where: c.project_id == ^project.id and c.name == ^"#{name}-telemetry"
      ) ->
        {:error, "A telemetry credential named #{name}-telemetry already exists."}

      true ->
        :ok
    end
  end

  defp model_text(%{"login" => "client"}),
    do: "harness keeps its own login and model"

  defp model_text(%{"model" => model}), do: "model #{model}"

  defp consequences(project, params, window, capture) do
    [
      "You own both credentials. Anyone holding the key can send requests as project " <>
        "#{project.name}#{login_consequence(params)}.",
      "Its budget of $#{params["budget_usd"]} #{window} is checked against approximate " <>
        "pre-request estimates and asynchronous spend counters, so it is not a hard dollar " <>
        "ceiling, and spend on models without a price is not counted against it.",
      "The telemetry credential can only submit execution traces and annotations for the project.",
      KeyCreate.capture_consequence(capture),
      "The configuration points the harness at this gateway's own address, set when you " <>
        "approve; the harness cannot choose it.",
      "Both credentials and the configuration are shown once, on the approval page, and never " <>
        "to the harness. They stop working in #{days_text(params["expires_in_days"])}."
    ]
  end

  defp login_consequence(%{"login" => "client"}),
    do: ", beside the harness's own provider login, to whatever model the harness names"

  defp login_consequence(%{"model" => model}), do: ", to #{model}"

  defp days_text(1), do: "1 day"
  defp days_text(days), do: "#{days} days"

  defp message(:stale_revision), do: :stale_revision
  defp message(:forbidden), do: :forbidden
  defp message(reason) when is_binary(reason), do: reason
  defp message({:invalid, field, text}), do: "The bundle's #{field} #{text}."

  defp message({:credential_policy_exceeded, _violations}),
    do: "The bundle exceeds the project's credential policy."

  defp message({step, %Ecto.Changeset{errors: errors}})
       when step in [:model_key, :telemetry_credential] do
    case {Keyword.has_key?(errors, :name), errors[:raw_capture]} do
      {true, _capture} -> "A credential with that name already exists."
      {false, {text, _}} -> text
      {false, nil} -> "The bundle could not be created."
    end
  end

  defp message(_reason), do: "The bundle could not be created."
end
