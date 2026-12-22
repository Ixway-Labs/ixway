defmodule Mix.Tasks.Ixway.Enrich do
  @shortdoc "Measures high-reuse components with count_tokens and pins them"

  @moduledoc """
  The L2 enrichment pass (ADR-0028), opt-in by invocation.

      mix ixway.enrich [--limit 50] [--backend ID] [--rpm 50] [--dry-run]
      mix ixway.enrich --repin          # free: no backend, no API calls

  Every run **re-pins first**, then measures. Re-pinning applies memoized
  measurements to spans that have none — the spans a re-derive reset, and the
  spans that arrived after the measurement was taken — and costs nothing.
  Measuring then selects the most valuable *unmeasured* components — tool
  definitions and system text with retained content, ranked by their live
  estimated share — measures each by isolated anchor differencing against an
  Anthropic-dialect `count_tokens` endpoint, memoizes the result forever, and
  applies the successful measurements together, renormalizing each span once
  so its sum is exactly what was billed. Each measurement is memoized before
  publication; an interrupted pass can recover its pins with `--repin`.

  ## Run `--repin` after any reingest

  Unchanged derivations retain pins. A changed attribution calculation
  replaces them while the memo that stops the
  component being re-measured survives. `mix ixway.enrich --repin` restores
  them for free and needs no backend at all; it belongs immediately after
  `mix ixway.reingest --stale` in any upgrade sequence.

  ## Why this is a task and not a daemon

  Measuring spends the operator's API budget (one counting call per new
  component, plus one anchor per model per run), so it runs when invoked and
  never otherwise — the same posture as `mix ixway.reingest`. Memoization
  makes it cheap to run repeatedly: a component measured once is never
  measured again, success or failure.

  ## Backend selection

  `--backend ID`, or the first configured backend that speaks the Anthropic
  dialect, declares `supports_count_tokens`, and holds credentials of its
  own. `client_passthrough` backends cannot serve here — the gateway holds
  no key on their behalf — which is the honest reason this feature waited.

  A 429 waits out `retry-after` and retries the candidate once; a 400 is
  memoized as failed and never retried; anything else is left unmemoized
  for a later run.
  """

  use Mix.Task

  alias Ixway.Dialect.Anthropic
  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.Observe.Enrich

  @requirements ["app.start"]

  @switches [
    limit: :integer,
    backend: :string,
    rpm: :integer,
    dry_run: :boolean,
    repin: :boolean
  ]

  @impl Mix.Task
  def run(argv) do
    {opts, _rest, _invalid} = OptionParser.parse(argv, strict: @switches)

    repin()

    unless opts[:repin], do: measure(opts)
  end

  # Free and unconditional: memoized measurements that lost their pins to a
  # re-derive, or whose spans were derived after the measurement was taken.
  defp repin do
    case Enrich.repin() do
      %{pinned: 0, skipped: 0} ->
        :ok

      %{pinned: pinned, skipped: skipped} ->
        Mix.shell().info(
          "Re-pinned #{pinned} span(s) from memoized measurements " <>
            "(#{skipped} left alone), no API calls spent."
        )
    end
  end

  defp measure(opts) do
    candidates = Enrich.candidates(opts[:limit] || 50)

    cond do
      candidates == [] ->
        Mix.shell().info("Nothing to measure — no unmeasured retained components in reach.")

      opts[:dry_run] ->
        Mix.shell().info("#{length(candidates)} candidate(s) would be measured:")

        Enum.each(candidates, fn candidate ->
          Mix.shell().info(
            "  #{candidate.block_type} ~#{candidate.estimated_tokens} tokens " <>
              "(#{candidate.tokenizer_family}, via #{candidate.model})"
          )
        end)

      true ->
        run_against(endpoint!(opts[:backend]), candidates, opts[:rpm] || 50)
    end
  end

  defp run_against(endpoint, candidates, rpm) do
    # One counting call per candidate, plus one anchor per distinct model;
    # pace on the call, coarsely.
    interval_ms = div(60_000, max(rpm, 1))
    empty = %{measured: 0, failed: 0, pending: []}

    {totals, _anchors} =
      Enum.reduce(candidates, {empty, %{}}, fn candidate, {totals, anchors} ->
        Process.sleep(interval_ms)

        case anchor(anchors, candidate.model, endpoint) do
          {:ok, anchor, anchors} ->
            outcome = Enrich.measure(candidate, endpoint, [], anchor)
            {settle(candidate, outcome, endpoint, anchor, totals, _retried = false), anchors}

          {:error, reason} ->
            Mix.shell().error(
              "  anchor for #{candidate.model} → #{inspect(reason)} (left for a re-run)"
            )

            {totals, anchors}
        end
      end)

    %{pinned: pinned, skipped: skipped} = Enrich.pin_many(Enum.reverse(totals.pending))

    Mix.shell().info(
      "\n#{totals.measured} measured, #{totals.failed} memoized as failed, " <>
        "#{pinned} span(s) pinned, #{skipped} span(s) left alone."
    )
  end

  # The anchor body states nothing but the model, so its count is taken once
  # per model per run rather than once per candidate.
  defp anchor(anchors, model, endpoint) do
    case Map.fetch(anchors, model) do
      {:ok, anchor} ->
        {:ok, anchor, anchors}

      :error ->
        with {:ok, anchor} <- Enrich.anchor(model, endpoint) do
          {:ok, anchor, Map.put(anchors, model, anchor)}
        end
    end
  end

  defp settle(candidate, outcome, endpoint, anchor, totals, retried?) do
    case outcome do
      {:ok, tokens} ->
        Enrich.record(candidate, {:ok, tokens})

        Mix.shell().info(
          "  #{candidate.block_type} → #{tokens} tokens (memoized; pins applied together)"
        )

        totals
        |> Map.update!(:measured, &(&1 + 1))
        |> Map.update!(:pending, &[{candidate, tokens} | &1])

      {:error, :rejected} ->
        Enrich.record(candidate, {:error, :rejected})
        Mix.shell().info("  #{candidate.block_type} → rejected; memoized, never retried")
        Map.update!(totals, :failed, &(&1 + 1))

      {:error, {:rate_limited, seconds}} when not retried? ->
        Mix.shell().info("  rate limited — waiting #{seconds}s")
        Process.sleep(seconds * 1000)
        retry = Enrich.measure(candidate, endpoint, [], anchor)
        settle(candidate, retry, endpoint, anchor, totals, true)

      {:error, reason} ->
        # Transient by assumption: not memoized, so a later run retries it.
        Mix.shell().error("  #{candidate.block_type} → #{inspect(reason)} (left for a re-run)")
        totals
    end
  end

  defp endpoint!(backend_id) do
    # `--backend ID` picks *which* eligible backend, not whether eligibility
    # applies: naming one that speaks another dialect or cannot count tokens
    # spends real calls on 404s and memoizes the failures forever.
    backend =
      case backend_id do
        nil -> Enum.find(Registry.backends(), &eligible?/1)
        id -> Enum.find(Registry.backends(), &(&1.id == id and eligible?(&1)))
      end

    unless backend do
      Mix.raise("""
      No usable backend. The enrichment needs an Anthropic-dialect backend with
      supports_count_tokens and credentials of its own (client_passthrough
      holds no key the gateway can spend). Pass --backend ID to pick one.
      """)
    end

    case Backend.resolve_auth(backend) do
      {:headers, headers} ->
        %{
          url: backend.base_url <> Anthropic.upstream_path(:count_tokens),
          headers:
            headers ++
              [{"anthropic-version", "2023-06-01"}, {"content-type", "application/json"}]
        }

      _no_own_credentials ->
        Mix.raise("Backend #{backend.id} holds no credentials of its own.")
    end
  end

  defp eligible?(backend) do
    backend.dialect == :anthropic and backend.supports_count_tokens and
      match?({:headers, _headers}, Backend.resolve_auth(backend))
  end
end
