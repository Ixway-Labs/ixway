defmodule Ixway.Bench.PageTest do
  # Pure rendering, plus one read of the committed report.
  use ExUnit.Case, async: true

  alias Ixway.Bench.Page

  @report %{
    "meta" => %{
      "measured_at" => "2026-08-06T21:12:00.000000Z",
      "iterations" => 200,
      "concurrency" => 20,
      "chunks_per_stream" => 202,
      "otp" => "29",
      "elixir" => "1.20.3",
      "schedulers" => 14
    },
    "ttft_ms" => %{
      "direct" => %{"p50" => 0.116, "p99" => 0.335},
      "proxied" => %{"p50" => 0.259, "p99" => 0.783},
      "added_p50" => 0.143,
      "added_p99" => 0.448,
      "ratio_p50" => 2.23
    },
    "per_chunk_ms" => %{"added_p50" => 0.003, "added_p99" => 0.009},
    "concurrent_ttft_ms" => %{
      "direct" => %{"p50" => 0.805, "p99" => 8.037},
      "proxied" => %{"p50" => 3.053, "p99" => 14.345},
      "ratio_p50" => 3.79
    },
    "sustained" => %{
      "offered_rps" => 100,
      "duration_ms" => 10_000,
      "requests" => 1_000,
      "succeeded" => 1_000,
      "success_rate" => 1.0,
      "achieved_rps" => 100.1,
      "ttft_ms" => %{"p50" => 0.557, "p99" => 0.912},
      "peak_rss_mb" => 191.8,
      "baseline_rss_mb" => 187.0,
      "rss_growth_mb" => 4.8,
      "schedule_slip_ms" => %{"p50" => 0.0, "max" => 0.001},
      "stub_profile" => %{"kind" => "none"}
    }
  }

  defp render(report), do: report |> Page.render() |> IO.iodata_to_binary()

  test "states the two headline numbers with their percentiles" do
    page = render(@report)

    assert page =~ "| **Gateway-added TTFT** | 0.143ms | 0.448ms |"
    assert page =~ "| **Gateway-added per-chunk relay latency** | 0.003ms | 0.009ms |"
    assert page =~ "p50: **2.23×**"
  end

  test "attaches the methodology to the numbers rather than to a footnote" do
    page = render(@report)

    assert page =~ "A canned SSE stream of 202 chunks is fetched twice"
    assert page =~ "interleaved request by request** (200 pairs)"
    assert page =~ "The gate is\nthe p50; the p99 is reported, not gated."
  end

  test "says plainly what is not measured, including the comparison" do
    page = render(@report)

    assert page =~ "Not an end-to-end latency claim"
    assert page =~ "No competitor measurement is in this snapshot"
    assert page =~ "Client-side differences and server intervals differ"
  end

  test "renders the sustained lane with its open-loop caveat and slip audit" do
    page = render(@report)

    assert page =~ "100 requests per second offered for 10 seconds, **open loop**"
    assert page =~ "| Success rate | 100.0% (1000/1000) |"
    assert page =~ "| Peak RSS | 191.8MB (from a 187.0MB baseline, growth 4.8MB) |"
    assert page =~ "Schedule slip is the harness auditing itself"
  end

  test "describes a misbehaving backend rather than implying an instant one" do
    report =
      put_in(@report, ["sustained", "stub_profile"], %{
        "kind" => "profile",
        "latency_ms" => %{"p50" => 250, "p90" => 900, "p99" => 2_500},
        "failure_rate" => 0.05
      })

    assert render(report) =~
             "misbehaving stub — latency p50/p90/p99 250/900/2500ms, 5.0% injected failures"
  end

  test "a skipped sustained lane says so instead of rendering a blank table" do
    page = render(Map.put(@report, "sustained", nil))

    assert page =~ "Not measured in this run (`--skip-sustained`)"
    refute page =~ "Success rate"
  end

  test "a missing measurement renders as an em dash, never as a plausible zero" do
    report = put_in(@report, ["ttft_ms", "added_p99"], nil)

    assert render(report) =~ "| **Gateway-added TTFT** | 0.143ms | — |"
  end

  test "uses the supplied report's date and measurements rather than the published run" do
    report =
      @report
      |> put_in(["meta", "measured_at"], "2026-01-02T03:04:05Z")
      |> put_in(["ttft_ms", "added_p50"], 12.345)

    page = render(report)

    assert page =~ "Measured 2026-01-02T03:04:05Z on OTP 29 / Elixir 1.20.3"
    assert page =~ "| **Gateway-added TTFT** | 12.345ms | 0.448ms |"
    refute page =~ @report["meta"]["measured_at"]
  end

  test "names no maintainer bench task, since the public site indexes the page source" do
    page = render(@report)

    refute page =~ ~r/bench\.(overhead|page)|GENERATED|<!--/
    assert page =~ "[testing guide](testing.md#gateway-and-routing-benchmarks)"
  end

  test "the committed page matches the committed report" do
    # Guards the published numbers against drifting from the run behind them
    # — the same assertion `mix bench.page --check` makes, run by `mix test`
    # so it cannot be forgotten alongside a bench run.
    assert File.read!(Page.page_path()) == render(Page.read_report!()),
           "docs/performance.md is generated from docs/performance.json; " <>
             "regenerate it with `mix bench.page` instead of editing it"
  end
end
