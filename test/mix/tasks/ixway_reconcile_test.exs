defmodule Mix.Tasks.Ixway.ReconcileTest do
  @moduledoc """
  The task's command line, unchanged by the reconciliation page taking its
  reader and mapping into `Ixway.Billing.Invoice`: the same switches, the
  same fixture-shaped column defaults, the same report — and a malformed
  export refused with the sentence the page shows, rather than read as
  zeros.

  `run/1` is called directly, which skips `@requirements ["app.start"]`: the
  suite has already started the application.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Observe
  alias Ixway.Observe.Envelope
  alias Ixway.Pricing.Table
  alias Mix.Tasks.Ixway.Reconcile

  @model "recon-model"
  @backend "recon-task-backend"

  setup do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      Mix.shell(shell)
      Observe.sync()
    end)

    {:ok, _count} =
      Table.put_rows(
        for {usage_type, rate} <- [{"input", "3.00"}, {"output", "15.00"}] do
          %{
            pattern: @model,
            usage_type: usage_type,
            usd_per_million: Decimal.new(rate),
            effective_from: ~U[2026-01-01 00:00:00Z],
            provenance: "catalog"
          }
        end
      )

    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: DateTime.utc_now(),
      completed_at: DateTime.utc_now(),
      status: :ok,
      http_status: 200,
      stream: false,
      requested_model: @model,
      resolved_model: @model,
      backend_id: @backend,
      usage_override: %{"input_tokens" => 1_000_000, "output_tokens" => 100_000},
      session: %{id: "recon-task", agent_id: nil, parent: nil, source: "client_header"},
      request_body: ~s({"model":"#{@model}","messages":[]}),
      egress_path: :passthrough
    })

    Observe.sync()
    :ok
  end

  defp args(path, extra \\ []) do
    today = Date.utc_today()

    [
      path,
      "--provider",
      "fixture-provider",
      "--from",
      Date.to_iso8601(today),
      "--to",
      Date.to_iso8601(Date.add(today, 1)),
      "--backend",
      @backend
    ] ++ extra
  end

  defp output do
    receive do
      {:mix_shell, :info, [message]} -> message <> output()
    after
      0 -> ""
    end
  end

  test "reconciles with the default columns and --map pairs, and prints the decomposition" do
    Reconcile.run(
      args("test/support/fixtures/invoices/unmapped-usage-type.csv", [
        "--map",
        "Input=input",
        "--map",
        "Output=output"
      ])
    )

    report = output()
    assert report =~ "fixture-provider"
    assert report =~ ~r/invoice\s+\$4\.6500/
    assert report =~ ~r/computed\s+\$4\.5000/
    assert report =~ ~r/volume\s+\$0\.1500/
    assert report =~ "1 invoice line(s) had an unmapped usage type"
  end

  test "names the column a mapping asks for that the export lacks" do
    assert_raise Mix.Error, ~s(no column named "Spend"), fn ->
      Reconcile.run(args("test/support/fixtures/invoices/clean.csv", ["--usd-column", "Spend"]))
    end
  end

  @tag :tmp_dir
  test "refuses a malformed export with the line it is on", %{tmp_dir: dir} do
    path = Path.join(dir, "broken.csv")
    File.write!(path, "Model,Token type,Tokens,Cost (USD)\nrecon-model,Input,1000\n")

    assert_raise Mix.Error,
                 "could not read invoice: Line 2 has 3 fields, but the header has 4.",
                 fn -> Reconcile.run(args(path)) end
  end
end
