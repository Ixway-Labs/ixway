defmodule Ixway.Routing.Intelligence.EndpointProbe do
  @moduledoc "Explicit paid, synthetic endpoint checks through the same ReqLLM, reservations and usage ledger."
  alias Ixway.{Access, Repo}

  alias Ixway.Routing.Intelligence.{
    Admission,
    Billing,
    Client,
    Config,
    Judgment,
    Questions,
    Telemetry,
    Worker
  }

  @doc "A browser-initiated probe retains and rechecks its current privileged session."
  @spec run_checked(caller :: Ixway.Accounts.Scope.t(), name :: String.t(), opts :: keyword()) ::
          {:ok, map()} | {:error, atom()}
  def run_checked(caller, name, opts \\ []) do
    with false <- Repo.in_transaction?(),
         :ok <- Access.authorize(caller, :operator_manage),
         do: run(name, Keyword.put(opts, :authority, caller)),
         else: (_ -> {:error, :authority_revoked})
  end

  @doc "Executes two synthetic contract checks when evaluation is explicitly enabled for the profile."
  @spec run(String.t(), keyword()) :: tuple()
  def run(profile_name, opts \\ []) do
    with false <- Repo.in_transaction?(),
         true <- Keyword.get(opts, :evaluate, false),
         {:ok, profile} <- Config.fetch(profile_name),
         true <- profile["enabled"] do
      run_id = Ecto.UUID.generate()

      rows =
        Enum.map([{"Four.", 0}, {"Five.", 1}], fn {answer, expected} ->
          probe(run_id, profile_name, profile, answer, expected, opts[:authority])
        end)

      Ixway.Observe.sync()

      {:ok,
       %{
         run_id: run_id,
         profile_revision: Config.fingerprint(profile),
         question_revision: Questions.revision(),
         checks: rows,
         contract_passed: Enum.all?(rows, &(&1.verdict == "ready")),
         qualification:
           "Two synthetic contract checks only. Workload calibration, numerical parity, weights identity and actual-hardware capacity remain unqualified."
       }}
    else
      _ -> {:error, :explicit_evaluation_and_enabled_profile_required}
    end
  end

  defp admit(claim, caller) do
    Repo.transact(fn ->
      Access.lock!()

      with :ok <- authority(caller),
           {:ok, current} <- Config.fetch_current(claim.profile),
           true <- current["enabled"] and Config.fingerprint(current) == claim.profile_revision,
           :ok <- Admission.reserve(claim, current) do
        {:ok, :admitted}
      else
        {:error, reason} -> {:error, reason}
        _ -> {:error, :inactive_or_changed_policy}
      end
    end)
    |> case do
      {:ok, :admitted} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp authority(nil), do: :ok
  defp authority(caller), do: Access.authorize(caller, :operator_manage)

  defp probe(run_id, name, profile, answer, expected, authority) do
    state = %{
      "opening" => "What is two plus two?",
      "latest" => "What is two plus two?",
      "answer" => answer,
      "work_evidence" => []
    }

    now = DateTime.utc_now()
    hash = Config.fingerprint(state)

    {:ok, claim} =
      Worker.claim(%{
        claim_key: Config.fingerprint({run_id, hash}),
        request_id: run_id,
        session_id: "endpoint-probe:" <> run_id,
        intent: "endpoint-probe",
        generation: Config.fingerprint(profile),
        source: "probe",
        purpose: "answer",
        profile: name,
        profile_revision: Config.fingerprint(profile),
        question_revision: Questions.revision(),
        ask_hash: hash,
        input_hash: hash,
        provider: profile["provider"],
        requested_model: profile["model"],
        source_requested_at: now
      })

    {:ok, questions} = Questions.prepare("answer", [], profile)
    started = System.monotonic_time(:millisecond)

    context =
      Billing.capture(
        %{
          profile: name,
          profile_revision: claim.profile_revision,
          judgment_id: claim.id,
          purpose: "endpoint_probe",
          input_hash: hash
        },
        profile
      )

    result =
      with :ok <- admit(claim, authority),
           do: Client.evaluate(profile, state, questions)

    latency = System.monotonic_time(:millisecond) - started
    attempted = Repo.get!(Judgment, claim.id).attempted_at != nil

    ledger =
      if attempted,
        do:
          Billing.emit(
            context,
            profile,
            result,
            now
          )

    attrs =
      case result do
        {:ok, response} ->
          %{
            verdict: "ready",
            returned_model: response["model"],
            answers: response["answers"],
            usage: response["usage"],
            runtime_meta: response["runtime_meta"] || %{}
          }

        {:error, reason} ->
          %{
            verdict: if(attempted, do: "error", else: "excluded"),
            reason: Client.reason(reason),
            runtime_meta: if(is_map(reason), do: %{"error" => reason}, else: %{})
          }
      end

    attrs =
      Map.merge(attrs, %{
        judge_request_id: ledger,
        judged_at: DateTime.utc_now(),
        latency_ms: if(attempted, do: latency),
        timings: if(attempted, do: %{"judge_ms" => latency}, else: %{})
      })
      |> Map.merge(Admission.settled_reservation(result, profile))

    row = claim |> Ecto.Changeset.change(attrs) |> Repo.update!()
    Telemetry.judgment(row)

    %{
      judgment_id: row.id,
      ledger_request_id: ledger,
      verdict: row.verdict,
      reason: row.reason,
      actual_model: row.returned_model,
      latency_ms: row.latency_ms,
      usage: row.usage,
      expected_escalation: expected,
      probabilities: get_in(row.answers, ["adequacy", "probabilities"])
    }
  end
end
