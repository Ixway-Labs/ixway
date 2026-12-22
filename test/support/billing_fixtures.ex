defmodule Ixway.BillingFixtures do
  @moduledoc false
  alias Ixway.Billing.{Authority, Document, Event, Governance, Projector, Statements}
  alias Ixway.Economics.{Tariff, Tariffs}
  alias Ixway.Gateway.{BillingPolicy, Keys, RoutingDecision}
  alias Ixway.{Observe, Repo}
  alias Ixway.Observe.{Envelope, RequestRecord}
  alias Ixway.Routing.Intelligence.Config

  def setup_authority(_) do
    old = Application.get_env(:ixway, Authority)
    cache = :ets.lookup(BillingPolicy, :snapshot)
    Application.put_env(:ixway, Authority, mode: :self_hosted)
    BillingPolicy.replace(%{})

    ExUnit.Callbacks.on_exit(fn ->
      Observe.sync()

      if old,
        do: Application.put_env(:ixway, Authority, old),
        else: Application.delete_env(:ixway, Authority)

      :ets.delete(BillingPolicy, :snapshot)
      Enum.each(cache, &:ets.insert(BillingPolicy, &1))
    end)

    :ok
  end

  def tariff(rate, model \\ "economical") do
    %{
      "route" => %{"backend" => "billing-cloud", "model" => model},
      "tariff" => %{
        "currency" => "USD",
        "source" => "contract:verified-rate",
        "coverage" => "request",
        "effective_from" => "2020-01-01T00:00:00Z",
        "components" =>
          for(
            meter <- ~w(input output),
            do: %{
              "id" => meter,
              "meter" => meter,
              "rate" => rate,
              "per" => 1_000_000,
              "when" => %{},
              "charge_scope" => "full_request"
            }
          )
      }
    }
  end

  def activate(scope, kind, body, actor \\ "user:owner") do
    {:ok, doc} = Governance.propose(scope, kind, body, actor)
    {:ok, _} = Governance.transition(scope, doc.id, "customer_approve", doc.revision, actor)
    {:ok, _} = Governance.transition(scope, doc.id, "platform_approve", doc.revision, actor)
    {:ok, doc} = Governance.transition(scope, doc.id, "activate", doc.revision, actor)
    doc
  end

  @doc """
  An active savings agreement as an earlier release recorded it.

  No new agreement can be proposed (ADR-0303), so this writes the document
  and its approval events directly, in the shape the retired
  `Terms.normalize(_, "agreement", _, _)` produced, through the same
  immutability triggers.
  """
  def agreement(scope \\ BillingPolicy.scope(nil)) do
    baseline = activate(scope, "tariff", tariff("30", "baseline"))
    actual = activate(scope, "tariff", tariff("3"))
    expensive = activate(scope, "tariff", tariff("60", "expensive"))
    agreement(scope, baseline, [actual, expensive])
  end

  def agreement(scope, baseline, actuals, refs \\ %{}) do
    body =
      Map.merge(
        %{
          "contract_ref" => "contract:1",
          "quality_ref" => "quality:1",
          "attribution_ref" => "attribution:1",
          "methodology" => "measured_usage_tier_for_tier_v2",
          "repricing_policy" => "new_agreement",
          "effective_from" => "2020-01-01T00:00:00Z",
          "effective_to" => "2100-01-01T00:00:00Z",
          "share_rate" => "0.25",
          "baseline_tariff_id" => baseline.id,
          "actual_tariff_ids" => Enum.map(actuals, & &1.id),
          "baseline_terms" => %{
            "api" => "interactive",
            "service_tier" => "standard",
            "region" => "global"
          },
          "currency" => "USD",
          "scope" => "all_project_traffic",
          "baseline" => Governance.snapshot(baseline),
          "actual_tariffs" => Map.new(actuals, &{&1.subject, Governance.snapshot(&1)}),
          "pricing_version" => Tariff.version()
        },
        refs
      )

    recorded(scope, "agreement", body["effective_from"] <> "/" <> body["effective_to"], body)
  end

  @doc "An active quarterly statement as an earlier release recorded it (see `agreement/1`)."
  def statement(agreement, params) do
    {:ok, report} = Statements.preview(agreement.scope_id, params, "user:owner")
    "ready_for_approval" = report["eligibility"]
    subject = String.slice(params["from"], 0, 10) <> "/" <> String.slice(params["to"], 0, 10)

    recorded(agreement.scope_id, "statement", subject, %{
      "request" => Map.take(params, ~w(agreement_id from to evidence)),
      "report" => report
    })
  end

  @doc """
  A financial document of any kind as an earlier release left it: proposed,
  approved (both approvals) or active, with the events the triggers require.
  """
  def recorded(scope, kind, subject, body, state \\ "active", actor \\ "user:owner") do
    body = body |> Jason.encode!() |> Jason.decode!()

    doc =
      Repo.insert!(%Document{
        scope_id: scope,
        kind: kind,
        subject: subject,
        body: body,
        proposed_by: actor,
        revision: Config.fingerprint({scope, kind, body})
      })

    doc =
      Enum.reduce_while(
        [
          {"approved", ~w(customer_approve platform_approve)},
          {"active", ~w(activate)}
        ],
        doc,
        fn
          _step, %{state: ^state} = doc ->
            {:halt, doc}

          {next, actions}, doc ->
            for action <- actions,
                do:
                  Repo.insert!(%Event{
                    document_id: doc.id,
                    revision: doc.revision,
                    action: action,
                    actor: actor,
                    authority_mode: "self_hosted"
                  })

            {:cont, Repo.update!(Ecto.Changeset.change(doc, state: next))}
        end
      )

    Projector.refresh()
    Repo.get!(Document, doc.id)
  end

  def settle(opts \\ []) do
    {:ok, key, _} =
      Keys.create_key(%{
        name: "financial-#{Ecto.UUID.generate()}",
        role: Keyword.get(opts, :role)
      })

    model = Keyword.get(opts, :model, "economical")
    target = %{backend: "billing-cloud", model: model}
    body = %{"model" => model, "messages" => [%{"role" => "user", "content" => "Hello"}]}

    decision =
      Tariffs.capture(
        %RoutingDecision{
          candidates: [target],
          selected: target,
          attempts: Keyword.get(opts, :attempts, [])
        },
        body,
        key
      )

    usage =
      Keyword.get(opts, :usage, %{
        "input_tokens" => 1_000_000,
        "output_tokens" => 0,
        "input_includes_cached" => false,
        "usage_complete" => true
      })

    id = Ecto.UUID.generate()

    Observe.emit(%Envelope{
      key: key,
      ingress_dialect: Keyword.get(opts, :dialect, :anthropic),
      egress_path: :passthrough,
      method: "POST",
      path: "/v1/messages",
      requested_at: ~U[2026-02-01 12:00:00.000000Z],
      completed_at: ~U[2026-02-01 12:00:01.000000Z],
      request_ids: %{ours: id},
      requested_model: model,
      resolved_model: model,
      backend_id: "billing-cloud",
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{id: Ecto.UUID.generate(), source: "client_header"},
      request_body: Jason.encode!(body),
      response_body: Keyword.get(opts, :response_body),
      usage_override: usage,
      routing_decision: decision
    })

    Observe.sync()
    Repo.get!(RequestRecord, id)
  end

  def statement_params(agreement, routes \\ %{}) do
    %{
      "agreement_id" => agreement.id,
      "from" => "2026-01-01T00:00:00Z",
      "to" => "2026-04-01T00:00:00Z",
      "evidence" => %{
        "routes" => routes,
        "reconciliation_ref" => "provider:invoice",
        "quality_ref" => "evaluation:passed",
        "completeness_ref" => "usage-export:complete",
        "sha256" => String.duplicate("a", 64)
      }
    }
  end
end
