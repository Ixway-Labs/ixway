defmodule Ixway.MCP.Toolsets.Efficiency do
  @moduledoc """
  Efficiency findings over the control MCP (ADR-0281 decisions 8 and 9),
  behind the `findings` grant scope. Reads only: this toolset does not
  record a review.

    * `list_findings` — consolidated recommendations (`Ixway.Efficiency.issues/2`)
      in the grant's projects; by default only those about the holder's own
      work, as `/me/findings` shows.
    * `get_finding` — one recommendation with its occurrence summary and
      example metadata (`Ixway.Efficiency.issue/2`). No evidence content.
    * `get_improvement_prompt` — the metadata-only prompt
      (`Ixway.Efficiency.PromptDelivery.preview/3`, which admits the holder's own
      work, checks `export_aggregate` for everything else and audits the export)
      plus its workflow steps and the review-table instruction.

  `Ixway.Efficiency.Scope` decides disclosure (custody, individual-level
  insight, minimum group size); this module only narrows the projects to the
  token's limit. Organization roll-ups (`Ixway.Efficiency.Rollup`) are not
  served here. Unknown money stays null.
  """
  @behaviour Ixway.MCP.Toolset

  alias Ixway.{Efficiency, Repo}
  alias Ixway.Efficiency.{Finding, Issue}
  alias Ixway.MCP.{Context, Grant, Tool}
  alias Ixway.MCP.Toolsets.Support

  @statuses ~w(open reviewed dismissed resolved)
  @audiences ~w(mine visible)
  # Each project in a token's list is read separately; this bounds the work.
  @max_projects 25

  @metrics ~w(
    distinct_requests positions result_count result_bytes stored_byte_occurrences
    local_token_occurrences known_local_token_occurrences token_counted_positions
    token_total_positions token_coverage estimated_attributable_input_cost_usd
    known_estimated_attributable_input_cost_usd attributable_cost_coverage
    associated_cost_usd known_associated_cost_usd associated_cost_coverage
    provider_input_tokens provider_usage_requests example_count accounting_basis
  )
  @money ~w(estimated_attributable_input_cost_usd known_estimated_attributable_input_cost_usd
            associated_cost_usd known_associated_cost_usd)
  @coverage ~w(partial evidence_unavailable child_limit_reached position_limit_reached
               examples_partial examples_limit_reached supporting_findings examples_total
               examples_shown retained_positions scope)a

  @review_table [
    "file",
    "current",
    "proposed",
    "why",
    "expected effect (state its unknowns)",
    "rollback"
  ]

  @impl true
  def tools, do: [list_tool(), get_tool(), prompt_tool()]

  @impl true
  def call(_name, args, _context) when not is_map(args),
    do: {:error, "Arguments must be a JSON object."}

  def call("list_findings", args, %Context{} = context) do
    with :ok <- Support.known_keys(args, ~w(audience status limit), "list_findings"),
         {:ok, audience} <- Support.one_of(args, "audience", "mine", @audiences),
         {:ok, status} <- Support.one_of(args, "status", nil, @statuses),
         {:ok, limit} <- Support.integer(args, "limit", 20, 1..50) do
      list(context, audience, status, limit)
    end
  end

  def call("get_finding", args, %Context{} = context) do
    with :ok <- Support.known_keys(args, ~w(finding_id example_limit), "get_finding"),
         {:ok, id} <- Support.uuid(args, "finding_id"),
         {:ok, examples} <- Support.integer(args, "example_limit", 10, 0..50) do
      get(context, id, examples)
    end
  end

  def call("get_improvement_prompt", args, %Context{} = context) do
    with :ok <-
           Support.known_keys(args, ~w(finding_id example_id type_id), "get_improvement_prompt"),
         {:ok, kind, id} <- prompt_target(args) do
      prompt(context, kind, id)
    end
  end

  def call(_name, _args, _context), do: {:error, "Unknown tool."}

  ## list_findings

  defp list(%Context{scope: scope, grant: grant}, audience, status, limit) do
    opts = [limit: limit, own_only: audience == "mine", status: status]

    reads =
      case grant.project_ids do
        :all ->
          [Efficiency.issues(scope, opts)]

        ids ->
          ids
          |> Enum.uniq()
          |> Enum.take(@max_projects)
          |> Enum.map(&project_issues(scope, &1, opts))
      end

    with {:ok, issues} <- merge(reads) do
      definitions = definitions(scope)

      shown =
        issues
        |> Enum.sort_by(&sort_key/1, :desc)
        |> Enum.take(limit)
        |> Enum.map(&issue(&1, definitions))

      {:ok,
       Support.fit(%{
         "source" => "efficiency_findings",
         "audience" => audience,
         "status" => status,
         "findings" => shown,
         "count" => length(shown),
         "projects_limited" =>
           is_list(grant.project_ids) and length(Enum.uniq(grant.project_ids)) > @max_projects,
         "note" => list_note()
       })}
    end
  end

  defp project_issues(scope, project_id, opts),
    do: Efficiency.issues(scope, Keyword.put(opts, :project_id, project_id))

  defp merge(reads) do
    Enum.reduce_while(reads, {:ok, []}, fn
      {:ok, rows}, {:ok, acc} -> {:cont, {:ok, acc ++ rows}}
      {:error, reason}, _acc -> {:halt, {:error, message(reason)}}
    end)
  end

  defp sort_key(%{last_seen_at: %DateTime{} = at}), do: {1, DateTime.to_unix(at, :microsecond)}
  defp sort_key(_issue), do: {0, 0}

  defp list_note,
    do:
      "Recommendations are review opportunities, not proof of waste. Metrics describe the " <>
        "currently authorized retained view; capped counts are lower bounds and partial " <>
        "coverage is not evidence of absence. avoidable_cost_usd and verified_savings_usd " <>
        "stay null until measured: unknown, never zero. Do not add metrics across findings."

  ## get_finding

  defp get(%Context{scope: scope, grant: grant}, id, example_limit) do
    with :ok <- in_grant(grant, Issue, id),
         {:ok, detail} <- read_issue(scope, id),
         :ok <- project_in_grant(grant, detail.issue.project_id) do
      definitions = definitions(scope)
      examples = Enum.take(detail.examples, example_limit)

      {:ok,
       Support.fit(%{
         "source" => "efficiency_finding",
         "finding" => issue(detail.issue, definitions),
         "occurrences" => occurrences(detail),
         "examples" => Enum.map(examples, &example/1),
         "examples_returned" => length(examples),
         "reviews" => Enum.map(detail.reviews, &review/1),
         "review_evidence_revision" => detail.review_evidence_revision,
         "note" =>
           "Occurrence figures cover currently authorized retained input positions; no " <>
             "evidence content is returned here. Review rationale is content-gated in " <>
             "Ixway and is not returned over MCP; read it on the finding's page. Recording " <>
             "a review is not available over MCP yet."
       })}
    end
  end

  defp read_issue(scope, id) do
    case Efficiency.issue(scope, id) do
      {:ok, detail} -> {:ok, detail}
      {:error, reason} -> {:error, message(reason)}
    end
  end

  defp occurrences(%{issue: issue, coverage: coverage}) do
    metrics = issue.metrics

    %{
      "supporting_findings" => coverage[:supporting_findings],
      "distinct_requests" => metrics["distinct_requests"],
      "positions" => metrics["positions"],
      "distinct_results" => metrics["result_count"],
      "bytes" => %{
        "result_bytes" => metrics["result_bytes"],
        "stored_byte_occurrences" => metrics["stored_byte_occurrences"]
      },
      "local_tokens" => %{
        "occurrences" => metrics["local_token_occurrences"],
        "known_subtotal" => metrics["known_local_token_occurrences"],
        "counted_positions" => metrics["token_counted_positions"],
        "total_positions" => metrics["token_total_positions"],
        "coverage" => metrics["token_coverage"],
        "basis" => "local tokenizer estimate of the stored representation, not provider usage"
      },
      "coverage" => coverage_map(coverage)
    }
  end

  defp example(example) do
    %{
      "id" => example.id,
      "type_id" => example.type_id,
      "type_version" => example.type_version,
      "review_state" => example.review_state,
      "review_revision" => example.review_revision,
      "verification_state" => example.verification_state,
      "observation_state" => example.observation_state,
      "first_seen_at" => example.first_seen_at,
      "last_seen_at" => example.last_seen_at,
      "metrics" => metrics(example.metrics)
    }
  end

  # Rationale and remediation references are person-written and shown in
  # Ixway only with content disclosure, so this toolset leaves them out.
  defp review(review) do
    %{
      "revision" => review.revision,
      "status" => review.status,
      "recorded_at" => review.inserted_at
    }
  end

  ## get_improvement_prompt

  defp prompt_target(args) do
    case Map.take(args, ~w(finding_id example_id type_id)) |> Map.to_list() do
      [{"finding_id", _}] ->
        with {:ok, id} <- Support.uuid(args, "finding_id"), do: {:ok, :issue, id}

      [{"example_id", _}] ->
        with {:ok, id} <- Support.uuid(args, "example_id"), do: {:ok, :finding, id}

      [{"type_id", id}] when is_binary(id) and byte_size(id) in 1..200 ->
        {:ok, :type, id}

      _ ->
        {:error, "get_improvement_prompt takes exactly one of finding_id, example_id or type_id"}
    end
  end

  defp prompt(%Context{scope: scope, grant: grant}, kind, id) do
    with :ok <- prompt_in_grant(grant, kind, id) do
      case Efficiency.improvement_prompt(scope, kind, id) do
        {:ok, prompt} -> {:ok, Support.fit(prompt_result(prompt))}
        {:error, reason} -> {:error, message(reason)}
      end
    end
  end

  defp prompt_in_grant(_grant, :type, _id), do: :ok
  defp prompt_in_grant(grant, :issue, id), do: in_grant(grant, Issue, id)
  defp prompt_in_grant(grant, :finding, id), do: in_grant(grant, Finding, id)

  defp prompt_result(prompt) do
    %{
      "source" => "efficiency_improvement_prompt",
      "title" => prompt.title,
      "text" => prompt.text,
      "workflow_steps" => workflow_steps(prompt.text),
      "template_revision" => prompt.template_revision,
      "type_id" => prompt.type_id,
      "type_version" => prompt.type_version,
      "context_kind" => Atom.to_string(prompt.context_kind),
      "review_table" => %{
        "columns" => @review_table,
        "instruction" =>
          "Before changing anything, show the person a table with one row per proposed " <>
            "change and these columns: file, current, proposed, why, expected effect (with " <>
            "what is unknown), rollback. Then wait for their explicit approval; change " <>
            "nothing they have not approved. Ixway cannot see that table, and resolving a " <>
            "review is not evidence of improvement."
      },
      "note" =>
        "The text carries only bounded metadata (counts, states, timestamps, links), never " <>
          "captured content or derived narratives. Links need your own authenticated access."
    }
  end

  defp workflow_steps(text) do
    text
    |> String.split("Work instructions:", parts: 2)
    |> Enum.at(1, "")
    |> String.split("\n")
    |> Enum.filter(&Regex.match?(~r/^\d+\. /, &1))
  end

  ## Shared

  # A token limited to projects reads only rows in them. The row's project
  # is looked up before the scoped read so a call outside the limit reads
  # nothing; it is the same answer as a missing id.
  defp in_grant(%Grant{project_ids: :all}, _schema, _id), do: :ok

  defp in_grant(%Grant{} = grant, schema, id) do
    case Repo.get(schema, id) do
      %{project_id: project_id} when is_binary(project_id) ->
        project_in_grant(grant, project_id)

      _ ->
        {:error, message(:not_found)}
    end
  end

  defp project_in_grant(grant, project_id) do
    if Grant.narrow(grant, [project_id]) == [],
      do: {:error, message(:not_found)},
      else: :ok
  end

  defp definitions(scope) do
    case Efficiency.library(scope) do
      {:ok, definitions} -> Map.new(definitions, &{&1["type_id"], &1})
      _ -> %{}
    end
  end

  defp issue(issue, definitions) do
    definition = Map.get(definitions, issue.type_id, %{})

    %{
      "id" => issue.id,
      "project_id" => issue.project_id,
      "type_id" => issue.type_id,
      "type_version" => definition["type_version"],
      "title" => issue.title,
      "claim" => definition["claim"],
      "recommendation" => issue.recommendation,
      "audience" => issue.scope_kind,
      "audience_label" => issue.scope_label,
      "review_state" => issue.review_state,
      "review_revision" => issue.review_revision,
      "verification_state" => issue.verification_state,
      "evidence_changed" => issue.evidence_changed,
      "first_seen_at" => issue.first_seen_at,
      "last_seen_at" => issue.last_seen_at,
      "metrics" => metrics(issue.metrics),
      "coverage" => coverage_map(issue.coverage),
      "avoidable_cost_usd" => Support.money(issue.metrics["avoidable_cost_usd"]),
      "verified_savings_usd" => Support.money(issue.metrics["verified_savings_usd"])
    }
  end

  defp metrics(metrics) do
    for key <- @metrics, into: %{} do
      value = Map.get(metrics, key)
      {key, if(key in @money, do: Support.money(value), else: value)}
    end
  end

  defp coverage_map(coverage) do
    for key <- @coverage, Map.has_key?(coverage, key), into: %{} do
      {Atom.to_string(key), Map.fetch!(coverage, key)}
    end
  end

  defp message(:not_found),
    do: "No finding with that id is visible to you in this token's projects."

  defp message(:forbidden),
    do:
      "Your current access does not allow this. Improvement prompts for a finding about " <>
        "somebody else's or shared work also need aggregate export on its project."

  defp message(:invalid_limit), do: "limit must be an integer from 1 to 50"
  defp message(:invalid_target), do: "Name a finding, an example or a type."
  defp message(_reason), do: "The findings could not be read."

  ## Definitions

  defp list_tool do
    %Tool{
      name: "list_findings",
      title: "List efficiency findings",
      description:
        "Efficiency recommendations Ixway found in recorded traffic, newest evidence first, in " <>
          "this token's projects. audience mine (default) lists only recommendations about " <>
          "your own personal-key work, as Personal › Findings does; visible also lists shared " <>
          "project work you may read. status filters by review state (open, reviewed, " <>
          "dismissed, resolved); limit 1-50 (default 20). Each finding has its id, type id and " <>
          "version, catalog claim, review state and revision, verification state, first and " <>
          "last seen, bounded metrics with coverage, and avoidable_cost_usd and " <>
          "verified_savings_usd, null when unknown (never zero). Other people's findings " <>
          "appear only where the installation discloses individual-level insight; your own " <>
          "always do. No evidence content.",
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "audience" => %{"type" => "string", "enum" => @audiences, "default" => "mine"},
          "status" => %{"type" => "string", "enum" => @statuses},
          "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 50, "default" => 20}
        },
        "additionalProperties" => false
      },
      output_schema: %{
        "type" => "object",
        "properties" => %{
          "findings" => %{"type" => "array", "items" => %{"type" => "object"}},
          "count" => %{"type" => "integer"}
        },
        "required" => ["findings", "count"]
      },
      grant_scope: :findings,
      required_action: :query_read,
      annotations: Support.annotations("List efficiency findings")
    }
  end

  defp get_tool do
    %Tool{
      name: "get_finding",
      title: "Get one efficiency finding",
      description:
        "One efficiency recommendation by the id list_findings returned: its claim, review " <>
          "and verification state, and an occurrence summary (supporting findings, distinct " <>
          "requests, positions, stored bytes, local token estimates with coverage), with up to " <>
          "example_limit example findings (default 10, at most 50; metadata only) and the " <>
          "review history. No evidence content. Unknown values stay null.",
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "finding_id" => %{"type" => "string", "format" => "uuid"},
          "example_limit" => %{
            "type" => "integer",
            "minimum" => 0,
            "maximum" => 50,
            "default" => 10
          }
        },
        "required" => ["finding_id"],
        "additionalProperties" => false
      },
      output_schema: %{
        "type" => "object",
        "properties" => %{
          "finding" => %{"type" => "object"},
          "occurrences" => %{"type" => "object"},
          "examples" => %{"type" => "array", "items" => %{"type" => "object"}}
        },
        "required" => ["finding", "occurrences"]
      },
      grant_scope: :findings,
      required_action: :query_read,
      annotations: Support.annotations("Get one efficiency finding")
    }
  end

  defp prompt_tool do
    %Tool{
      name: "get_improvement_prompt",
      title: "Get an improvement prompt",
      description:
        "The improvement prompt for a finding (finding_id from list_findings), one example " <>
          "(example_id from get_finding), or a catalog type's generic template (type_id). " <>
          "Pass exactly one. The text carries only bounded metadata, never captured content, " <>
          "with workflow_steps for reviewing the change in this repository and harness. " <>
          "Before changing anything, show the person the review_table (file, current, " <>
          "proposed, why, expected effect with unknowns, rollback) and wait for approval. A " <>
          "prompt about your own work needs nothing more; any other finding's prompt needs " <>
          "aggregate export on its project. The export is audited.",
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "finding_id" => %{"type" => "string", "format" => "uuid"},
          "example_id" => %{"type" => "string", "format" => "uuid"},
          "type_id" => %{"type" => "string", "maxLength" => 200}
        },
        "additionalProperties" => false
      },
      output_schema: %{
        "type" => "object",
        "properties" => %{
          "text" => %{"type" => "string"},
          "workflow_steps" => %{"type" => "array", "items" => %{"type" => "string"}},
          "review_table" => %{"type" => "object"}
        },
        "required" => ["text", "workflow_steps", "review_table"]
      },
      grant_scope: :findings,
      required_action: :query_read,
      annotations: Support.annotations("Get an improvement prompt")
    }
  end
end
