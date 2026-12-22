defmodule Ixway.Demo.GatewayRehearsalTest do
  use Ixway.DataCase, async: false
  alias Ixway.Demo.{GatewayRehearsal, Safety}
  alias Ixway.Demo.GatewayRehearsalBoundary, as: Boundary
  alias Ixway.DemoRuntime
  alias Ixway.Gateway.{Key, Keys, Registry}
  alias Ixway.Observe.{RawCapture, RequestRecord}
  alias Mix.Tasks.Ixway.Demo.Gateway, as: Task

  setup do
    DemoRuntime.setup()
    :ok
  end

  test "six real socket cases settle, derive, correlate and revoke the normal credential" do
    context = context!()
    original = Application.get_env(:ixway, Ixway.Gateway)
    observe_cold_translation()
    assert {:ok, report} = GatewayRehearsal.run(context)
    assert_received {:translation_catalogue_ready, true}
    assert report.requests == 6
    assert report.actual_stub_calls == 7
    assert report.external_provider_calls == 0
    assert report.derived_jobs == 6
    assert Repo.aggregate(RequestRecord, :count) == 6
    assert Repo.aggregate(RawCapture, :count) == 6

    # The mock backends are local with no declared token rate, so the local
    # pricing policy prices them: $0.00 by policy by default (ADR-0300).
    for row <- Repo.all(RequestRecord) do
      if row.unpriced do
        assert row.interrupted and is_nil(row.cost_usd)
      else
        assert row.cost_provenance == "policy_zero"
        assert Decimal.equal?(row.cost_usd, 0)
      end

      assert Boundary.local_policy?(row) or row.interrupted
    end

    assert Enum.all?(Repo.all(Key), &(&1.status == "revoked" and &1.custody_kind == "system"))
    assert Registry.backends() == []
    assert Application.get_env(:ixway, Ixway.Gateway) == original
    assert :ok = Safety.validate_context(context)
    assert Enum.find(report.cases, &(&1.case_id == "keepalive")).keepalive_comments > 0
    assert Enum.find(report.cases, &(&1.case_id == "translated")).terminal_seen
    interrupted = Enum.find(report.cases, &(&1.case_id == "interrupted"))
    assert interrupted.interrupted
    refute interrupted.terminal_seen
    fallback = Enum.find(report.cases, &(&1.case_id == "failover"))
    assert fallback.dispatched_backend == "demo-gateway-fallback"
    assert Enum.map(fallback.stub_hits, & &1.backend) == ["primary", "fallback"]

    for {_kind, url} <- report.listeners do
      assert {:error, :econnrefused} =
               :gen_tcp.connect(
                 {127, 0, 0, 1},
                 URI.parse(url).port,
                 [:binary, active: false],
                 1_000
               )
    end

    assert report.limits.gateway_requests == 6
    assert report.limits.stub_calls == 12
    refute inspect(report) =~ "ixk_"
    assert {:error, :gateway_rehearsal_already_ran} = GatewayRehearsal.run(context)
  end

  test "allowance rejects every external or effect-widening variation" do
    context = context!()
    expected = allowance()
    assert Boundary.safe_allowance?(expected)
    [head | tail] = expected.gateway[:backends]

    for backend <- [
          %{head | base_url: "https://example.com"},
          %{head | auth: :provider},
          %{head | supports_count_tokens: true},
          %{head | credentials: [%{id: "real"}]}
        ] do
      altered = %{expected | gateway: Keyword.put(expected.gateway, :backends, [backend | tail])}
      refute Boundary.safe_allowance?(altered)

      assert {:error, :unsafe_gateway_rehearsal_allowance} =
               Safety.with_gateway_rehearsal(context, altered, fn -> flunk("called") end)
    end

    refute Boundary.safe_allowance?(%{expected | stub_url: "http://localhost:9"})
    refute Boundary.safe_allowance?(Map.put(expected, :extra, true))
    assert Repo.aggregate(Key, :count) == 0
  end

  test "exceptions revoke the exact owned key and restore all runtime state" do
    context = context!()
    runtime = Application.get_env(:ixway, :demo_runtime)
    gateway = Application.get_env(:ixway, Ixway.Gateway)
    allowance = allowance()

    assert_raise RuntimeError, "interrupted rehearsal", fn ->
      Safety.with_gateway_rehearsal(context, allowance, fn ->
        {:ok, _key, _discarded} =
          Keys.create_key_system(%{
            name: allowance.key_name,
            expires_at: allowance.key_expires_at,
            raw_capture: true
          })

        assert :ok = Safety.validate_context(context, phase: :gateway_rehearsal)
        raise "interrupted rehearsal"
      end)
    end

    assert Repo.get_by!(Key, name: allowance.key_name).status == "revoked"
    assert Application.get_env(:ixway, :demo_runtime) == runtime
    assert Application.get_env(:ixway, Ixway.Gateway) == gateway
    assert Registry.backends() == []
  end

  test "actual in-memory routing drift invalidates the exact allowed runtime" do
    context = context!()

    assert :ok =
             Safety.with_gateway_rehearsal(context, allowance(), fn ->
               assert Boundary.running_safe?()
               original = Registry.snapshot()

               intent = %Ixway.Gateway.Intent{
                 name: "synthetic-drift",
                 capability: :standard,
                 targets: []
               }

               Registry.put_intent(intent)
               refute Boundary.running_safe?()
               assert {:error, _} = Safety.validate_context(context, phase: :gateway_rehearsal)
               Registry.restore(original)

               for replacement <- [
                     %{aliases: %{}},
                     %{baseline: %{model: "synthetic-drift"}},
                     %{catalog_defaults: %{anthropic: "synthetic-drift"}}
                   ] do
                 Registry.restore(Map.merge(original, replacement))
                 refute Boundary.running_safe?()
                 Registry.restore(original)
               end

               :ok
             end)

    assert Registry.backends() == []
  end

  test "foreign keys and changed manifests fail closed" do
    context = context!()
    {:ok, key, _discarded} = Keys.create_key_system(%{name: "foreign"})

    assert {:error, :foreign_gateway_rehearsal_data} =
             Safety.with_gateway_rehearsal(context, allowance(), fn -> flunk("called") end)

    assert Repo.get!(Key, key.id).status == "active"
  end

  test "CLI and runtime bounds are explicit" do
    assert Task.options!(["--dry-run"]) == [dry_run: true]
    assert_raise Mix.Error, fn -> Task.options!([]) end
    assert_raise OptionParser.ParseError, fn -> Task.options!(["--provider", "real"]) end
    assert {:error, :invalid_rehearsal_options} = GatewayRehearsal.run(%{}, timeout: 100_000)
  end

  test "dry-run receipt is atomic, private and identifies the actual source" do
    path =
      Path.join(System.tmp_dir!(), "gateway-receipt-#{System.unique_integer([:positive])}.json")

    on_exit(fn -> File.rm(path) end)
    Task.run(["--dry-run", "--receipt", path])
    bytes = File.read!(path)
    receipt = Jason.decode!(bytes)
    assert receipt["planned_gateway_requests"] == 6
    assert is_boolean(receipt["source"]["dirty"])
    assert is_binary(receipt["source"]["revision"])
    assert Bitwise.band(File.stat!(path).mode, 0o077) == 0
    refute bytes =~ "ixk_"
    assert Path.wildcard(path <> ".*") == []
  end

  # Model discovery is local setup. It must not consume the translated
  # request's two-second receive budget, even in the first VM to run it.
  defp observe_cold_translation do
    prior = LLMDB.Catalog.get()
    handler = make_ref()

    on_exit(fn ->
      :telemetry.detach(handler)

      if prior,
        do: LLMDB.Catalog.put!(prior.snapshot, prior.opts),
        else: LLMDB.Catalog.clear!()
    end)

    :ok = LLMDB.Catalog.clear!()

    :ok =
      :telemetry.attach(
        handler,
        [:finch, :request, :start],
        &__MODULE__.observe_request/4,
        self()
      )
  end

  def observe_request(_, _, %{request: %{path: "/v1/chat/completions"}}, caller)
      when caller == self() do
    send(caller, {:translation_catalogue_ready, not is_nil(LLMDB.Catalog.snapshot())})
  end

  def observe_request(_, _, _, _), do: :ok

  defp context! do
    {:ok, context} =
      Safety.authorize_seed(
        dataset_id: Boundary.dataset_id(),
        anchored_at: DateTime.utc_now() |> DateTime.truncate(:second),
        specification: Boundary.specification()
      )

    context
  end

  defp allowance do
    stub = "http://127.0.0.1:9"

    %{
      gateway: Boundary.runtime(stub),
      stub_url: stub,
      gateway_url: "http://127.0.0.1:8",
      key_name: Boundary.key_name(),
      key_expires_at: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.add(300)
    }
  end
end
