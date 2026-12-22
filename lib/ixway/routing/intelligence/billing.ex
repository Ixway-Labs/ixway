defmodule Ixway.Routing.Intelligence.Billing do
  @moduledoc "Internal typed evaluations settle through Observe with immutable declared-rate evidence."
  alias Ixway.Economics.Tariffs
  alias Ixway.Gateway.RoutingDecision
  alias Ixway.Observe
  alias Ixway.Observe.Envelope

  @doc "Records an internal evaluation with its usage and declared price basis for settlement."
  @spec emit(context :: map(), profile :: map(), result :: tuple(), started :: DateTime.t()) ::
          String.t()
  def emit(context, profile, result, started) do
    id = Ecto.UUID.generate()

    response =
      case result do
        {:ok, response} -> response
        _ -> %{}
      end

    usage = normalize_usage(response["usage"])
    key = if context[:key], do: %{context.key | raw_capture: false}, else: nil

    decision = context[:billing_decision] || legacy_decision(context, profile)

    Observe.emit(%Envelope{
      key: key,
      ingress_dialect: :system_one,
      egress_path: :system_one,
      method: "POST",
      path: "/v1/systemone",
      auth_mode: :internal_service,
      requested_at: started,
      upstream_started_at: started,
      completed_at: DateTime.utc_now(),
      request_ids: %{ours: id, upstream: response["request_id"]},
      requested_model: profile["model"],
      resolved_model: response["model"] || profile["model"],
      backend_id: backend(context),
      status: if(match?({:ok, _}, result), do: :ok, else: :error),
      http_status: if(match?({:ok, _}, result), do: 200, else: nil),
      error: error(result),
      stream: false,
      usage_override: usage,
      session: %{project_id: context[:project_id], source: "generated"},
      request_body:
        Jason.encode!(%{"model" => profile["model"], "input_hash" => context[:input_hash]}),
      response_body: nil,
      routing_decision: decision
    })

    id
  end

  @doc "Captures approved financial terms before a paid judge call begins."
  @spec capture(map(), map()) :: map()
  def capture(context, profile) do
    decision = legacy_decision(context, profile)

    captured =
      Tariffs.capture(
        decision,
        %{"state" => %{}, "questions" => %{}},
        context[:key] || %{project_id: context[:project_id]}
      )

    Map.put(context, :billing_decision, captured)
  end

  defp legacy_decision(context, profile) do
    decision = %RoutingDecision{
      requested_model: profile["model"],
      resolved_via: :internal_service,
      reason: :system_one,
      candidates: [%{backend: backend(context), model: profile["model"]}],
      feature_values: %{
        system_one: %{
          "rates" => profile["rates"],
          "profile_revision" => context.profile_revision,
          "source_request_id" => context[:request_id],
          "judgment_id" => context[:judgment_id],
          "purpose" => context[:purpose],
          "input_hash" => context[:input_hash]
        }
      }
    }

    decision
  end

  defp backend(context), do: "system_one:" <> (context[:profile] || context.profile_revision)

  @doc "Preserves the reported input and output counts and marks whether both counts are usable."
  @spec normalize_usage(usage :: map() | nil) :: map() | nil
  def normalize_usage(%{"input_tokens" => input, "output_tokens" => output}) do
    %{
      "input_tokens" => input,
      "output_tokens" => output,
      "input_includes_cached" => false,
      "usage_complete" => is_integer(input) and input >= 0 and is_integer(output) and output >= 0
    }
  end

  def normalize_usage(_), do: nil

  @doc "Prices complete usage at the recorded input and output rates or reports the evaluation as unpriced."
  @spec cost(usage :: map() | nil, basis :: map()) :: map()
  def cost(%{"usage_complete" => true} = usage, %{
        "rates" => %{"input" => input, "output" => output, "source" => _source}
      }) do
    lines =
      for {kind, rate} <- [{"input", input}, {"output", output}] do
        tokens = usage[kind <> "_tokens"]
        price = Decimal.new(rate)

        %{
          usage_type: kind,
          tokens: tokens,
          usd_per_million: price,
          usd: Decimal.div(Decimal.mult(price, Decimal.new(tokens)), Decimal.new(1_000_000)),
          provenance: "operator",
          row_id: nil
        }
      end

    %{
      cost_usd: Enum.reduce(lines, Decimal.new(0), &Decimal.add(&2, &1.usd)),
      provenance: "operator",
      unpriced: false,
      line_items: lines,
      row_ids: [],
      basis: "system_one_declared"
    }
  end

  def cost(_usage, _basis),
    do: %{
      cost_usd: nil,
      provenance: nil,
      unpriced: true,
      line_items: [],
      row_ids: [],
      basis: "system_one_unpriced"
    }

  defp error({:ok, _}), do: nil
  defp error({:error, %{} = reason}), do: Map.take(reason, ~w(type status code reason))
  defp error({:error, reason}), do: %{type: to_string(reason)}
end
