defmodule Ixway.Routing.Intelligence.Client do
  @moduledoc "Strict ReqLLM evaluation with explicit credentials, model identity, budgets and no retries."
  alias Ixway.Gateway.Qualification.DecisionCompute
  alias Ixway.ManagedPolicy
  alias Ixway.ManagedPolicy.Gateway, as: ManagedGateway
  alias Ixway.Operator.Secrets
  alias Ixway.Routing.Intelligence.{Config, Evaluation, QuestionSet, RuntimeMetadata}
  alias Ixway.Security.CredentialEnv
  alias ReqLLM.Error.API.{Request, Response, Timeout}

  @doc "Resolves credentials and submits a bounded, single-attempt evaluation."
  @spec evaluate(profile :: map(), state :: map() | list() | String.t(), questions :: term()) ::
          {:ok, map()} | {:error, atom() | map()}
  def evaluate(profile, state, questions) do
    # Match the serving configuration's effective credential, including a
    # legacy omitted field. Standalone direct callers retain their existing
    # transport/test declarations rather than gaining a second validator.
    profile = Config.with_defaults(profile)

    with :ok <- DecisionCompute.check(profile),
         {:ok, credential} <- credential(profile),
         {:ok, response} <- Evaluation.run(profile, credential, state, questions),
         {:ok, raw} <- validate(profile, questions, response),
         {:ok, meta} <- metadata(profile, raw) do
      {:ok,
       %{
         "model" => response.model,
         "request_id" => bounded(raw[:ixway_request_id]),
         "answers" =>
           Map.new(raw["answers"], fn {id, answer} ->
             {id, Map.take(answer, ~w(type choice probabilities confidence noul score legend))}
           end),
         "usage" => Map.new(~w(input_tokens output_tokens), &{&1, raw["usage"][&1]}),
         "runtime_meta" => meta,
         "attempts" => 1
       }}
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      {:error, error} -> error_result(profile, error)
    end
  rescue
    _exception -> {:error, :client_failure}
  catch
    :exit, _reason -> {:error, :client_failure}
  end

  defp validate(%{"model" => model}, questions, %ReqLLM.Response{model: model} = response) do
    raw = response.provider_meta.raw_response
    answers = raw["answers"]

    if map_size(answers) == map_size(questions) and
         Enum.all?(questions, fn {id, question} ->
           QuestionSet.valid_answer?(question, answers[id])
         end) and
         Enum.all?(~w(input_tokens output_tokens), &token_count?(raw["usage"][&1])) do
      {:ok, raw}
    else
      {:error, :response_validation}
    end
  end

  defp validate(_profile, _questions, _response), do: {:error, :response_contract}

  defp token_count?(count), do: is_nil(count) or (is_integer(count) and count >= 0)

  defp metadata(%{"return_meta" => true}, raw), do: RuntimeMetadata.project(raw["meta"])
  defp metadata(_, _), do: {:ok, nil}

  defp error_result(profile, error) do
    {type, status, details} = classify_error(error)

    if profile["return_meta"] do
      {:error,
       %{
         "type" => Atom.to_string(type),
         "status" => status,
         "code" => details[:runtime_code],
         "reason" => details[:runtime_reason]
       }}
    else
      {:error, type}
    end
  end

  defp classify_error(%Request{provider_code: "request_too_large"}),
    do: {:request_too_large, nil, %{}}

  defp classify_error(%Request{provider_code: "response_too_large"}),
    do: {:response_validation, nil, %{runtime_code: "response_too_large"}}

  defp classify_error(%Request{cause: %Response{}}), do: {:response_validation, nil, %{}}
  defp classify_error(%Response{}), do: {:response_validation, nil, %{}}

  defp classify_error(%Request{status: status, response_body: body}) when is_integer(status),
    do: {:api_error, status, RuntimeMetadata.error(:api_error, body)}

  defp classify_error(%Request{cause: cause}), do: classify_error(cause)
  defp classify_error(%Timeout{}), do: {:timeout, nil, %{}}

  defp classify_error(%module{reason: reason})
       when module in [Req.TransportError, Finch.TransportError, Mint.TransportError] do
    type = if reason in [:timeout, :request_timeout], do: :timeout, else: :connection
    {type, nil, %{}}
  end

  defp classify_error(_), do: {:invalid_response, nil, %{}}

  @doc "Extracts the error type with a generic fallback for unrecognized failures."
  @spec reason(term()) :: String.t()
  def reason(%{"type" => type}) when is_binary(type), do: type
  def reason(type) when is_atom(type), do: Atom.to_string(type)
  def reason(_), do: "evaluation_refused"

  defp credential(%{"credential" => nil, "provider" => "endpoint"}), do: {:ok, nil}
  defp credential(%{"credential" => nil}), do: {:error, :credential_unavailable}

  defp credential(%{"credential" => %{"secret" => name}} = profile) do
    result =
      cond do
        ManagedPolicy.managed?() and ManagedGateway.host_judge?(profile) -> Secrets.fetch(name)
        ManagedPolicy.managed?() -> Secrets.fetch_provider(name)
        # The host's own namespace; see `Backend.fetch_secret/2`.
        String.starts_with?(name, "deployment.") -> Secrets.fetch(name)
        true -> Secrets.fetch_destination(name, "provider")
      end

    case result do
      {:ok, value} -> {:ok, value}
      :error -> {:error, :credential_unavailable}
    end
  end

  defp credential(%{"credential" => %{"env" => name}} = profile) do
    case if(not ManagedPolicy.managed?() or ManagedGateway.host_judge?(profile),
           do: CredentialEnv.fetch(name)
         ) do
      {:ok, value} -> {:ok, value}
      _ -> {:error, :credential_unavailable}
    end
  end

  defp bounded(value) when is_binary(value), do: String.slice(value, 0, 256)
  defp bounded(_), do: nil
end
