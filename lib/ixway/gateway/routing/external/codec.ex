defmodule Ixway.Gateway.Routing.External.Codec do
  @moduledoc """
  Pure encode/decode against Switchyard's verified `POST /v1/decision`
  contract (ADR-0082) — no HTTP here, just the wire shapes, checked at
  source against NVIDIA-NeMo/Switchyard commit `cf958179dd1d2f7237beca938db3010d02f2427a`
  (`crates/switchyard-server/src/lib.rs`'s `DecisionResponse`,
  `DecisionTargetResponse`, `DecisionLlmClientResponse`,
  `DecisionEndpointRequest`) and against that commit's own captured
  integration-test bodies (`crates/switchyard-server/tests/server.rs`).

  ## Request

      {"input_format": "openai_chat" | "openai_responses" | "anthropic_messages",
       "request": { "model": "<switchyard route id>", "messages": [...] }}

  `encode/2` only wraps — the caller has already rewritten `"model"` to the
  route id and, for inline mode, already redacted the body (ADR-0082
  decisions 6-7); this module never touches request content.

  ## Response (200)

      {
        "selected": {"target": "economy", "model": "model/weak",
                      "llm_client": {"format": "openai_chat", "base_url": "..."},
                      "extra_body": {}},
        "fallbacks": [ /* same shape, ordered */ ],
        "response": { ... }   // present only for a response-producing algorithm
      }

  `target` is the TOML target *key* the operator's `routes.toml` assigned
  (`Ixway.Gateway.Routing.External.TargetKey.slug/2`), never a string ixway
  should interpret on its own — every consumer joins on it via `TargetKey`,
  not on `model`. `response` is Rust's `#[serde(skip_serializing_if =
  "Option::is_none")]`: a decision-only route (no answer-model call) omits
  the key entirely rather than sending `null`, which `decode/1` treats the
  same as an explicit `null`.

  `decode/1` fails closed on anything that does not match this shape —
  wrong types, a missing `selected`, a body that is not even a JSON object —
  because a malformed response is attacker- or misconfiguration-controlled
  input from the operator's own router deployment, and a decode error here
  must never raise into the caller.
  """

  @typedoc "One target as Switchyard describes it — never dispatched to directly; joined via `TargetKey.slug/2` first."
  @type target :: %{
          target: String.t(),
          model: String.t(),
          format: String.t(),
          base_url: String.t(),
          extra_body: map()
        }

  @type decision :: %{
          selected: target(),
          fallbacks: [target()],
          response: map() | nil
        }

  @doc "Wraps an already-prepared request under the verified `/v1/decision` envelope."
  @spec encode(input_format :: atom(), request :: map()) :: map()
  def encode(input_format, request) when is_atom(input_format) and is_map(request) do
    %{"input_format" => Atom.to_string(input_format), "request" => request}
  end

  @doc "Decodes a `/v1/decision` response body. Fails closed on anything malformed, never raises."
  @spec decode(body :: term()) :: {:ok, decision()} | {:error, term()}
  def decode(%{"selected" => selected} = body) do
    with {:ok, selected_target} <- decode_target(selected),
         {:ok, fallbacks} <- decode_fallbacks(Map.get(body, "fallbacks", [])) do
      {:ok, %{selected: selected_target, fallbacks: fallbacks, response: decode_response(body)}}
    end
  end

  def decode(_other), do: {:error, :malformed_decision}

  defp decode_fallbacks(list) when is_list(list) do
    list
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case decode_target(item) do
        {:ok, target} -> {:cont, {:ok, [target | acc]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp decode_fallbacks(_other), do: {:error, :malformed_fallbacks}

  defp decode_target(%{
         "target" => target,
         "model" => model,
         "llm_client" => %{"format" => format, "base_url" => base_url},
         "extra_body" => extra_body
       })
       when is_binary(target) and is_binary(model) and is_binary(format) and is_binary(base_url) and
              is_map(extra_body) do
    {:ok,
     %{target: target, model: model, format: format, base_url: base_url, extra_body: extra_body}}
  end

  defp decode_target(_other), do: {:error, :malformed_target}

  defp decode_response(%{"response" => response}) when is_map(response), do: response
  defp decode_response(_body), do: nil
end
