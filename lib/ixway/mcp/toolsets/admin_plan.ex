defmodule Ixway.MCP.Toolsets.AdminPlan do
  @moduledoc """
  Planned changes and credential entry over the control MCP (ADR-0281
  decisions 5 and 6), behind the `admin:plan` grant scope.

    * `list_operations` — the operation kinds this person may plan, each with
      its tier, summary and argument schema, built from
      `Ixway.Admin.Operations.modules/0` so a new operation appears here
      without an edit.
    * `plan_changes` — `Ixway.Admin.Plans.propose/3`. It saves a plan and
      returns its table and approval link. It changes nothing else.
    * `get_plan`, `list_plans` — the person's own plans, with outcome
      summaries (never a one-time reveal) and, for a proposed plan, whether
      it has drifted (`Ixway.Admin.Plans.check/2`).
    * `withdraw_plan` — `Ixway.Admin.Plans.withdraw/2`: closes a proposed
      plan this token made, so a harness can clean up its own mistakes and
      free room under the per-token cap. It cannot touch another token's
      plans or approve anything.
    * `apply_plan` — never commits. Every plan is applied by the person from
      the approval page in their signed-in browser (decision 5), so this
      returns the plan's status and that link.
    * `request_credential_entry` — `Ixway.MCP.CredentialEntries.create/2`: a
      single-use Ixway page where the person pastes a key. The harness gets
      the page link and the secret's name, never a value.
    * `credential_entry_status` — waiting, stored or expired.

  ## Visibility

  The tools need the `admin:plan` grant scope and a role that holds at least
  one planning action (`Ixway.Admin.Operations.planner?/2`) globally or in a
  project the token covers. Neither requires fresh assurance, which a token
  never has; each operation checks its own permission when it is planned and
  again, assured, when the person approves it.

  ## Credential entry

  The link is always returned as text in the tool result, in every protocol
  era, and the tool never answers with a URL elicitation. A client may
  declare URL elicitation and still be unable to complete one: Claude Code
  in headless mode does, and the call then ends with an error, so the person
  never sees the link and the page it opened is unreachable. A retry
  carrying request state from an earlier elicitation still reports on that
  entry rather than opening another.

  ## Disclosure

  Every result passes through
  `Ixway.MCP.Toolsets.AdminSetup.Disclosure.finish/1`. Plan ids and entry
  ids are UUIDs and digests are grouped hex (`v1-xxxxxxxx-…`), which that
  pass keeps. The credential page link's 43-character base64url part reads
  as a token to it and would be withheld, so the link is set after the pass,
  deliberately: the person must be able to open it, and it is not a
  credential. It opens only for its holder, signed in and freshly assured,
  once, within a short time (`Ixway.MCP.CredentialEntries.ttl_minutes/0`).
  """

  @behaviour Ixway.MCP.Toolset

  alias Ixway.Access
  alias Ixway.Accounts.AuthAttempts
  alias Ixway.Admin.{Operations, Plan, Plans}
  alias Ixway.MCP.{Context, CredentialEntries, Grant, Tool}
  alias Ixway.MCP.Toolsets.AdminSetup.Disclosure
  alias Ixway.MCP.Toolsets.Support

  @approval_path "/configure/mcp-changes/"
  @columns ~w(index kind label target before after consequences egress)

  @link_instruction "Put approval_link in your reply exactly as given: it is a markdown " <>
                      "link, so leave it outside any code block, and do not show the bare URL " <>
                      "instead, so the person can click it rather than copy it."

  @show_instruction "Show the person this table and the approval link. " <>
                      @link_instruction <>
                      " Nothing changes until they approve the plan in Ixway; apply_plan " <>
                      "cannot apply it."

  @impl true
  def tools do
    [
      list_operations(),
      plan_changes(),
      get_plan(),
      list_plans(),
      apply_plan(),
      withdraw_plan(),
      request_credential_entry(),
      credential_entry_status()
    ]
  end

  @impl true
  def visible?(%Tool{}, %Context{} = context), do: planner?(context)

  defp planner?(%Context{scope: scope, grant: %Grant{project_ids: projects}}),
    do: Operations.planner?(scope, projects)

  @impl true
  def call(name, args, %Context{} = context) when is_map(args) do
    cond do
      not Grant.has?(context.grant, :admin_plan) ->
        {:error, "This token does not grant admin:plan."}

      not planner?(context) ->
        {:error, "Your role cannot plan changes."}

      true ->
        Access.pass(fn -> run(name, args, context) end)
    end
  end

  def call(_name, _args, _context), do: {:error, "Arguments must be a JSON object."}

  # Proposals and credential pages spend a stricter hourly budget per
  # person than ordinary calls (ADR-0281 decision 10).
  defp plan_budget(%Context{grant: %Grant{user_id: user_id}}) do
    if AuthAttempts.allow?(:mcp_plan, user_id),
      do: :ok,
      else:
        {:error,
         "Too many plans or credential pages this hour. Wait, or finish the ones already open."}
  end

  ## list_operations

  defp run("list_operations", args, %Context{scope: scope, grant: grant}) do
    with :ok <- Support.known_keys(args, [], "list_operations") do
      rows =
        for module <- Operations.modules(),
            grant.project_ids == :all or Operations.project_bound?(module.kind()),
            may = Operations.plannable(module, scope),
            may != false do
          %{
            kind: module.kind(),
            tier: module.tier(),
            summary: module.summary(),
            input_schema: module.input_schema(),
            may_plan: if(may == :unknown, do: "depends on the arguments", else: "yes")
          }
        end

      finish(%{
        operations: rows,
        note:
          "Pass these kinds and args to plan_changes. Tier 2 changes get a closer review on " <>
            "the approval page. Every plan is approved by the person in Ixway, and " <>
            "privacy, sign-in and access changes are never available here."
      })
    end
  end

  ## plan_changes

  defp run("plan_changes", args, context) do
    with :ok <- Support.known_keys(args, ~w(title operations), "plan_changes"),
         {:ok, title} <- required_text(args, "title"),
         {:ok, operations} <- operations(args),
         :ok <- plan_budget(context),
         {:ok, plan} <- Plans.propose(context, title, operations) do
      plan
      |> plan_view(context)
      |> Map.put(:instruction, @show_instruction)
      |> finish()
    end
  end

  ## get_plan

  defp run("get_plan", args, %Context{scope: scope} = context) do
    with :ok <- Support.known_keys(args, ["plan_id"], "get_plan"),
         {:ok, plan} <- own_plan(args, scope) do
      plan
      |> plan_view(context)
      |> Map.merge(drift(scope, plan))
      |> finish()
    end
  end

  ## list_plans

  defp run("list_plans", args, %Context{scope: scope} = context) do
    with :ok <- Support.known_keys(args, ~w(status limit), "list_plans"),
         {:ok, status} <- Support.one_of(args, "status", nil, Plan.statuses()),
         {:ok, limit} <- Support.integer(args, "limit", 20, 1..50) do
      plans =
        scope
        |> Plans.list(status: status, limit: limit)
        |> Enum.map(&plan_row(&1, context))

      finish(%{plans: plans, count: length(plans)})
    end
  end

  ## apply_plan

  defp run("apply_plan", args, %Context{scope: scope} = context) do
    with :ok <- Support.known_keys(args, ["plan_id"], "apply_plan"),
         {:ok, plan} <- own_plan(args, scope) do
      url = approval_url(context, plan)

      finish(%{
        plan_id: plan.id,
        status: plan.status,
        applied: plan.status == "applied",
        approval_url: url,
        approval_link: approval_link(context, plan),
        outcome: outcome(plan),
        message: apply_message(plan, approval_link(context, plan))
      })
    end
  end

  ## withdraw_plan

  defp run("withdraw_plan", args, context) do
    with :ok <- Support.known_keys(args, ["plan_id"], "withdraw_plan"),
         {:ok, plan_id} <- Support.uuid(args, "plan_id") do
      case Plans.withdraw(context, plan_id) do
        {:ok, plan} ->
          finish(%{
            plan_id: plan.id,
            status: plan.status,
            withdrawn: true,
            message: "Withdrawn. The person no longer sees it awaiting review."
          })

        {:error, :decided} ->
          {:error, "That plan is no longer awaiting review, so there is nothing to withdraw."}

        {:error, :not_found} ->
          {:error, "This token has no plan with that id."}
      end
    end
  end

  ## request_credential_entry

  defp run("request_credential_entry", args, context) do
    with :ok <- Support.known_keys(args, ~w(label purpose), "request_credential_entry") do
      case context.request_state do
        %{elicitation_ids: [entry_id]} -> entry_after_elicitation(context, entry_id)
        _first_call -> budgeted_entry(args, context)
      end
    end
  end

  ## credential_entry_status

  defp run("credential_entry_status", args, context) do
    with :ok <- Support.known_keys(args, ["entry_id"], "credential_entry_status"),
         {:ok, entry_id} <- Support.uuid(args, "entry_id") do
      case CredentialEntries.lookup(context, entry_id) do
        {:ok, state, entry} -> finish(entry_status(state, entry))
        {:error, :not_found} -> {:error, "No credential entry of this token has that id."}
      end
    end
  end

  defp run(_name, _args, _context), do: {:error, "Unknown tool."}

  ## Plans

  defp operations(%{"operations" => operations}) when is_list(operations) do
    if Enum.all?(operations, &is_map/1),
      do: {:ok, operations},
      else: {:error, ~s(Each operation is an object: {"kind": …, "args": {…}}.)}
  end

  defp operations(_args),
    do: {:error, ~s(Pass "operations": a list of {"kind": …, "args": {…}}.)}

  defp own_plan(args, scope) do
    with {:ok, plan_id} <- Support.uuid(args, "plan_id") do
      case Plans.get(scope, plan_id) do
        {:ok, plan} -> {:ok, plan}
        {:error, :not_found} -> {:error, "You have no plan with that id."}
      end
    end
  end

  defp plan_view(%Plan{} = plan, context) do
    %{
      plan_id: plan.id,
      title: Support.untrusted(plan.title, "plan title"),
      status: plan.status,
      tier: plan.tier,
      expires_at: plan.expires_at,
      decided_at: plan.decided_at,
      digest: plan.digest,
      approval_url: approval_url(context, plan),
      approval_link: approval_link(context, plan),
      untrusted_note: Support.untrusted_note(),
      columns: @columns,
      operations: table(plan),
      outcome: outcome(plan)
    }
  end

  defp plan_row(%Plan{} = plan, context) do
    %{
      plan_id: plan.id,
      title: Support.untrusted(plan.title, "plan title"),
      status: plan.status,
      tier: plan.tier,
      operations: length(plan.operations),
      created_at: plan.inserted_at,
      expires_at: plan.expires_at,
      decided_at: plan.decided_at,
      approval_url: approval_url(context, plan),
      approval_link: approval_link(context, plan)
    }
  end

  # The saved description of each operation, as the approval page shows it.
  # The fence is the plan's own state pin, not something to show.
  defp table(%Plan{operations: operations}) do
    operations
    |> Enum.with_index(1)
    |> Enum.map(fn {%{"kind" => kind, "description" => description}, index} ->
      %{
        index: index,
        kind: kind,
        label: description["label"],
        target: plan_text(description["target"]),
        before: plan_text(description["before"]),
        after: plan_text(description["after"]),
        consequences: description["consequences"] || [],
        egress: description["egress"] || []
      }
    end)
  end

  # `target`, `before` and `after` name and quote values other people wrote
  # (project, key and profile names, current settings), so they are labelled
  # as data. The label, consequences and egress warnings are Ixway's own
  # words and stay plain: an agent should weigh them as Ixway's, not discount
  # them as untrusted. Outcome summaries quote names, so they stay labelled.
  defp plan_text(value) when is_binary(value), do: Support.untrusted(value, "plan_change")
  defp plan_text(values) when is_list(values), do: Enum.map(values, &plan_text/1)

  defp plan_text(%{"untrusted_text" => _} = enveloped), do: enveloped

  defp plan_text(%{} = values),
    do: Map.new(values, fn {key, value} -> {key, plan_text(value)} end)

  defp plan_text(other), do: other

  # Applied plans list each operation's summary; failed ones say why. A
  # one-time reveal is never stored on the plan, so it cannot appear here.
  defp outcome(%Plan{outcome: nil}), do: nil

  defp outcome(%Plan{outcome: %{"results" => results}}) when is_list(results),
    do: %{results: plan_text(results)}

  defp outcome(%Plan{outcome: %{} = outcome}),
    do:
      outcome
      |> Map.take(["reason", "index", "message"])
      |> Map.update("message", nil, &plan_text/1)

  defp drift(scope, %Plan{status: "proposed"} = plan) do
    case Plans.check(scope, plan) do
      :current ->
        %{drift: "current"}

      :stale ->
        %{
          drift: "stale",
          drift_note:
            "What the plan changes has changed since it was made, so approval will refuse it. " <>
              "Plan the changes again."
        }

      {:error, message} ->
        %{drift: "refused", drift_note: message}
    end
  end

  defp drift(_scope, _plan), do: %{}

  defp approval_url(context, %Plan{id: id}), do: Context.url(context, @approval_path <> id)

  # The approval page as a markdown link a harness renders as clickable.
  defp approval_link(context, %Plan{} = plan),
    do: "[Review and approve this plan in Ixway](#{approval_url(context, plan)})"

  # Link text from a harness-supplied label, without what would end it.
  defp link_text(label), do: String.replace(to_string(label), ~r/[\[\]()\n]/, " ")

  defp apply_message(%Plan{status: "proposed"}, link),
    do:
      "Approve this plan in Ixway: #{link}. Nothing changes until the person approves it " <>
        "there. " <> @link_instruction

  defp apply_message(%Plan{status: "applied"}, _url), do: "This plan was already applied."

  defp apply_message(%Plan{status: "rejected", outcome: %{"reason" => "withdrawn"}}, _url),
    do: "This plan was withdrawn by its token."

  defp apply_message(%Plan{status: "rejected"}, _url), do: "The person rejected this plan."

  defp apply_message(%Plan{status: "expired"}, _url),
    do: "This plan expired before it was approved. Plan the changes again."

  defp apply_message(%Plan{status: "failed"}, _url),
    do: "This plan could not be applied; see outcome. Plan the changes again."

  ## Credential entry

  defp budgeted_entry(args, context) do
    with :ok <- plan_budget(context), do: open_entry(args, context)
  end

  defp open_entry(args, context) do
    attrs = %{"label" => args["label"], "purpose" => Map.get(args, "purpose", "provider")}

    with {:ok, entry, path} <- CredentialEntries.create(context, attrs) do
      url = Context.url(context, path)

      {:ok, structured} =
        finish(%{
          entry_id: entry.id,
          status: "waiting",
          secret_name: entry.secret_name,
          expires_at: entry.expires_at,
          instruction:
            "Show the person link, a markdown link, exactly as given and outside any code " <>
              "block so they can click it. Ask them to open it, sign in, and paste #{entry.label} " <>
              "there. Never ask them to paste it into this chat. Then call " <>
              "credential_entry_status with entry_id; once it is stored, name secret_name in " <>
              "the operation that needs it."
        })

      # Set after the disclosure pass on purpose (see the moduledoc): the
      # link's random part looks like a token but is the person's way in.
      structured =
        structured
        |> Map.put("url", url)
        |> Map.put("link", "[Open the Ixway page to paste #{link_text(entry.label)}](#{url})")

      {:ok, structured}
    end
  end

  defp entry_after_elicitation(context, entry_id) do
    case CredentialEntries.lookup(context, entry_id) do
      {:ok, state, entry} -> finish(entry_status(state, entry))
      {:error, :not_found} -> {:error, "The credential entry is no longer available."}
    end
  end

  defp entry_status(:stored, entry) do
    %{
      entry_id: entry.id,
      status: "stored",
      stored: true,
      secret_name: entry.secret_name,
      instruction: "The secret is stored. Name secret_name in the operation that needs it."
    }
  end

  defp entry_status(:waiting, entry) do
    %{
      entry_id: entry.id,
      status: "waiting",
      stored: false,
      expires_at: entry.expires_at,
      instruction:
        "The person has not saved it yet. Ask them to finish on the Ixway page, then call " <>
          "credential_entry_status again."
    }
  end

  defp entry_status(:expired, entry) do
    %{
      entry_id: entry.id,
      status: "expired",
      stored: false,
      instruction: "The page expired unused. Call request_credential_entry for a new one."
    }
  end

  ## Shared

  defp required_text(args, key) do
    case Map.get(args, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, "#{key} is required."}
    end
  end

  defp finish(result), do: Disclosure.finish(result)

  ## Definitions

  defp definition(name, title, description, properties, opts \\ []) do
    %Tool{
      name: name,
      title: title,
      description: description,
      input_schema:
        %{"type" => "object", "properties" => properties, "additionalProperties" => false}
        |> then(&if(opts[:required], do: Map.put(&1, "required", opts[:required]), else: &1)),
      grant_scope: :admin_plan,
      required_action: nil,
      annotations: annotations(title, Keyword.get(opts, :read_only, true))
    }
  end

  defp annotations(title, true), do: Support.annotations(title)

  defp annotations(title, false) do
    %{
      "title" => title,
      "readOnlyHint" => false,
      "destructiveHint" => false,
      "idempotentHint" => false,
      "openWorldHint" => false
    }
  end

  defp list_operations do
    definition(
      "list_operations",
      "List plannable operations",
      "The kinds of change you may plan now, each with its tier, a summary and the JSON " <>
        "Schema of its args, for plan_changes. Reads only.",
      %{}
    )
  end

  defp plan_changes do
    kinds = Enum.map_join(Operations.modules(), ", ", & &1.kind())

    definition(
      "plan_changes",
      "Plan changes",
      "Save a plan of changes for the person to approve in Ixway. It changes nothing else. " <>
        "operations: 1 to #{Plans.max_operations()} of {kind, args}; kinds: #{kinds} " <>
        "(list_operations gives each one's args). Returns plan_id, digest, the approval_url, " <>
        "approval_link (a markdown link to show as given, so the person can click it) " <>
        "and a table (label, target, before, after, consequences, egress) to show the person. " <>
        "The plan expires after #{Plans.ttl_minutes()} minutes; one token may have " <>
        "#{Plans.max_pending_per_token()} plans awaiting review at once.",
      %{
        "title" => %{
          "type" => "string",
          "minLength" => 1,
          "maxLength" => 120,
          "description" => "What the plan does, for the person."
        },
        "operations" => %{
          "type" => "array",
          "minItems" => 1,
          "maxItems" => Plans.max_operations(),
          "items" => %{
            "type" => "object",
            "properties" => %{
              "kind" => %{"type" => "string"},
              "args" => %{"type" => "object"}
            },
            "required" => ["kind"]
          }
        }
      },
      required: ["title", "operations"],
      read_only: false
    )
  end

  defp get_plan do
    definition(
      "get_plan",
      "Get a plan",
      "One of your plans: status, its table, outcome summaries once decided, the approval_url, " <>
        "and for a proposed plan whether it still matches current state (drift).",
      %{"plan_id" => %{"type" => "string", "format" => "uuid"}},
      required: ["plan_id"]
    )
  end

  defp list_plans do
    definition(
      "list_plans",
      "List plans",
      "Your plans, newest first. status filters (#{Enum.join(Plan.statuses(), ", ")}); limit 1-50 " <>
        "(default 20).",
      %{
        "status" => %{"type" => "string", "enum" => Plan.statuses()},
        "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 50, "default" => 20}
      }
    )
  end

  defp apply_plan do
    definition(
      "apply_plan",
      "Apply a plan",
      "Plans are applied only by the person, from the approval page in Ixway. This never " <>
        "applies anything: it returns the plan's status and its approval_url, or its outcome " <>
        "once decided.",
      %{"plan_id" => %{"type" => "string", "format" => "uuid"}},
      required: ["plan_id"]
    )
  end

  defp withdraw_plan do
    definition(
      "withdraw_plan",
      "Withdraw a plan",
      "Withdraw a proposed plan this token made, for example one planned by mistake. It " <>
        "changes nothing else and frees room: one token may have " <>
        "#{Plans.max_pending_per_token()} plans awaiting review, and a person " <>
        "#{Plans.max_pending()}. Another token's plans cannot be withdrawn here.",
      %{"plan_id" => %{"type" => "string", "format" => "uuid"}},
      required: ["plan_id"],
      read_only: false
    )
  end

  defp request_credential_entry do
    definition(
      "request_credential_entry",
      "Request a credential entry",
      "Opens a single-use Ixway page, valid #{CredentialEntries.ttl_minutes()} minutes, where " <>
        "the person pastes a key (label says which, such as \"OpenAI API key\"). Returns the " <>
        "page url, entry_id and the secret_name it will be stored under; the value never " <>
        "reaches you. purpose defaults to provider.",
      %{
        "label" => %{"type" => "string", "minLength" => 1, "maxLength" => 120},
        "purpose" => %{"type" => "string", "default" => "provider"}
      },
      required: ["label"],
      read_only: false
    )
  end

  defp credential_entry_status do
    definition(
      "credential_entry_status",
      "Credential entry status",
      "Whether the person has stored the key for a credential entry: waiting, stored (with " <>
        "secret_name) or expired. Never the value.",
      %{"entry_id" => %{"type" => "string", "format" => "uuid"}},
      required: ["entry_id"]
    )
  end
end
