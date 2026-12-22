defmodule Ixway.SharedRuntime.InferenceSettlement do
  @moduledoc false
  alias Ixway.Dialect.OpenAIChat
  alias Ixway.Egress.Result
  alias Ixway.Gateway.Key
  alias Ixway.Observe.{Envelope, Settlement}
  alias Ixway.Pricing

  @doc "Builds the capture-free settlement for an admitted route, preserving unknown usage for interrupted responses."
  @spec prepare(
          admission :: Ixway.SharedRuntime.KeyAuthority.inference_admission(),
          route :: Ixway.SharedRuntime.InferencePolicy.t(),
          id :: Ecto.UUID.t(),
          stream :: boolean(),
          at :: DateTime.t(),
          result :: Result.t(),
          outcome :: :ok | :upstream_error | :error
        ) :: Settlement.t()
  def prepare(admission, route, id, stream, at, %Result{} = result, outcome) do
    interrupted = result.gateway_cut or result.client_closed or result.upstream_dropped
    status = if interrupted, do: :gateway_error, else: outcome
    usage = usage(result, stream, interrupted)

    costing =
      Pricing.reference_cost(
        usage,
        %{"input" => route.input_rate, "output" => route.output_rate},
        route.id
      )

    key = %Key{
      id: admission.key_id,
      project_id: admission.project_id,
      credential_version: admission.credential_version,
      custody_kind: admission.custody.kind,
      owner_user_id: if(admission.custody.kind == "personal", do: admission.custody.subject),
      service_custodian_user_id:
        if(admission.custody.kind == "service", do: admission.custody.subject),
      application_id: admission.custody.app,
      raw_capture: false
    }

    envelope = %Envelope{
      key: key,
      ingress_dialect: :openai_chat,
      method: "POST",
      path: "/v1/chat/completions",
      requested_at: at,
      completed_at: result.completed_at,
      request_ids: %{ours: id},
      requested_model: route.model,
      resolved_model: route.model,
      backend_id: route.backend,
      status: status,
      http_status: result.http_status,
      stream: stream,
      interrupted: interrupted
    }

    fields = %{
      id: Ecto.UUID.dump!(id),
      project_id: Ecto.UUID.dump!(key.project_id),
      virtual_key_id: Ecto.UUID.dump!(key.id),
      requested_at: at,
      completed_at: result.completed_at,
      requested_model: route.model,
      resolved_model: route.model,
      backend_id: route.backend,
      status: Atom.to_string(status),
      http_status: result.http_status,
      interrupted: interrupted,
      cost_usd: costing.cost_usd,
      baseline_cost_usd: nil,
      saving_usd: nil,
      baseline_unpriced: true,
      unpriced: costing.unpriced,
      usage: usage,
      ingress_dialect: "openai_chat",
      egress_path: "passthrough",
      stream: stream,
      upstream_started_at: result.upstream_started_at,
      first_byte_at: result.first_byte_at,
      cost_provenance: if(costing.unpriced, do: nil, else: "negotiated"),
      policy_source: "shared_inference_v1",
      idempotency_key: :crypto.hash(:sha256, ["shared-inference-v1", id])
    }

    %Settlement{envelope: envelope, fields: fields, usage: usage, costing: costing}
  end

  defp usage(%Result{copy_truncated: true}, _, _), do: nil
  defp usage(_, _, true), do: nil

  defp usage(result, stream, false) do
    case OpenAIChat.extract_usage(stream, result.http_status, result.body) do
      {usage, %{"prompt_tokens" => input, "completion_tokens" => output}}
      when is_integer(input) and input >= 0 and is_integer(output) and output >= 0 ->
        usage

      _ ->
        nil
    end
  end
end
