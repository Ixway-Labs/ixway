defmodule Ixway.Observe.WouldCompressTest do
  @moduledoc """
  The would-compress estimate: the family sniff lands each sample
  where Headroom would route it, the floors hold at their edges, the one
  measured family really is lossless and really is measured, and the report
  counts a re-sent block on every send.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Observe
  alias Ixway.Observe.{Derive, Envelope, RequestRecord, WouldCompress}
  alias Ixway.Pricing.Table
  alias Ixway.Shape.Families.Log
  alias Ixway.Shape.Families.Search

  @model "would-compress-model"

  describe "family/1" do
    test "a JSON array of at least five maps is an array candidate" do
      rows = for i <- 1..5, do: %{"id" => i, "name" => "item-#{i}"}
      assert WouldCompress.family(Jason.encode!(rows)) == :json_array
    end

    test "a JSON array of four maps is not an array candidate" do
      rows = for i <- 1..4, do: %{"id" => i, "name" => "item-#{i}"}
      assert WouldCompress.family(Jason.encode!(rows)) == :json_object
    end

    test "a JSON object and an array of scalars pass through as objects" do
      assert WouldCompress.family(~s({"ok":true,"items":[1,2,3]})) == :json_object
      assert WouldCompress.family(~s([1,2,3,4,5,6])) == :json_object
    end

    test "a unified diff" do
      diff = """
      diff --git a/lib/a.ex b/lib/a.ex
      index 3b18e51..a1b2c3d 100644
      --- a/lib/a.ex
      +++ b/lib/a.ex
      @@ -1,4 +1,4 @@
       defmodule A do
      -  def go, do: 1
      +  def go, do: 2
       end
      """

      assert WouldCompress.family(diff) == :diff
    end

    test "ripgrep output" do
      search = """
      lib/ixway/observe/waste.ex:51:  import Ecto.Query
      lib/ixway/observe/waste.ex:53:  alias Ixway.Observe.{RequestRecord, TokenAttribution}
      lib/ixway/observe/spend.ex:12:  import Ecto.Query
      test/ixway/observe/waste_test.exs:18:  alias Ixway.Observe.{Derive, Envelope, RequestRecord, Waste}
      """

      assert WouldCompress.family(search) == :search
    end

    test "a Python traceback" do
      traceback = """
      Traceback (most recent call last):
        File "app.py", line 10, in <module>
          main()
        File "app.py", line 6, in main
          return 1 / 0
      ZeroDivisionError: division by zero
      """

      assert WouldCompress.family(traceback) == :log
    end

    test "timestamped log lines" do
      log = """
      2026-08-20T10:15:30Z INFO  booting
      2026-08-20T10:15:31Z WARN  slow disk
      2026-08-20T10:15:32Z ERROR failed to open /var/lib/x
      2026-08-20T10:15:33Z INFO  retrying
      """

      assert WouldCompress.family(log) == :log
    end

    test "plain prose" do
      prose = """
      The observation plane records every request the gateway proxies, and
      derives the prefix graph from the blocks those requests share. Nothing
      on the request path touches Postgres; everything here is derived later.
      """

      assert WouldCompress.family(prose) == :text
    end
  end

  describe "eligible?/1" do
    test "holds at the 512-byte floor" do
      refute WouldCompress.eligible?(%{byte_len: 511, block_type: "tool_result", char_len: 511})
      assert WouldCompress.eligible?(%{byte_len: 512, block_type: "tool_result", char_len: 512})
    end

    test "a block over the byte floor but under 50 estimated tokens is not eligible" do
      # tokens = ceil(char_len / 2.4) for a tool result: 100 chars is 42 tokens.
      refute WouldCompress.eligible?(%{byte_len: 600, block_type: "tool_result", char_len: 100})
      assert WouldCompress.eligible?(%{byte_len: 600, block_type: "tool_result", char_len: 120})
    end
  end

  defp uniform_rows(count) do
    for i <- 1..count do
      %{
        "id" => i,
        "name" => "item-#{i}",
        "status" => if(rem(i, 2) == 0, do: "active", else: "paused"),
        "score" => i * 1.5,
        "description" => "a description of item number #{i} for the report"
      }
    end
  end

  describe "estimate/1" do
    test "a uniform array is measured, and the compaction beats 15%" do
      content = Jason.encode!(uniform_rows(20))
      estimate = WouldCompress.estimate(content)

      assert estimate.family == :json_array
      assert estimate.method == :measured
      assert estimate.bytes_before == byte_size(content)
      assert estimate.bytes_after < 0.85 * estimate.bytes_before
    end

    test "a uniform array whose compaction saves under 15% is passthrough" do
      rows =
        for i <- 1..10 do
          %{
            "a" => :crypto.strong_rand_bytes(150) |> Base.encode16() |> Kernel.<>("#{i}"),
            "b" => :crypto.strong_rand_bytes(150) |> Base.encode16() |> Kernel.<>("#{i}")
          }
        end

      content = Jason.encode!(rows)
      estimate = WouldCompress.estimate(content)

      assert estimate.family == :json_array
      assert estimate.method == :passthrough
      assert estimate.bytes_after == estimate.bytes_before
    end

    test "a non-uniform array is passthrough" do
      rows = [%{"a" => 1}, %{"a" => 2}, %{"a" => 3}, %{"a" => 4}, %{"b" => 5}]
      estimate = WouldCompress.estimate(Jason.encode!(rows))

      assert estimate.family == :json_array
      assert estimate.method == :passthrough
    end

    test "a log is measured by rendering the lossless fold: repeats fold, a steady log passes through" do
      # Whatever the fold says is what the estimator says — never a ratio.
      steady = Enum.map_join(1..6, "\n", &"2026-08-20T10:15:0#{&1}Z INFO line #{&1}")
      estimate = WouldCompress.estimate(steady)
      assert estimate.family == :log

      case Log.fold(steady) do
        {:ok, folded} ->
          assert estimate.method == :measured
          assert estimate.bytes_after == byte_size(folded)

        :skip ->
          assert estimate.method == :passthrough
      end

      repeated =
        Enum.map_join(1..40, "\n", fn _i -> "2026-08-20T10:15:00Z INFO health check ok" end)

      assert %{family: :log, method: :measured} = estimate = WouldCompress.estimate(repeated)
      assert estimate.bytes_after < estimate.bytes_before
      {:ok, folded} = Log.fold(repeated)
      assert estimate.bytes_after == byte_size(folded)
    end

    test "a diff is measured by rendering the lossless fold, which a realistic diff does not clear" do
      diff =
        "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n" <>
          String.duplicate(" c\n", 40)

      assert %{family: :diff, method: :passthrough} = WouldCompress.estimate(diff)
    end

    test "search output is measured by rendering the lossless fold, never assumed" do
      # One hit per file folds to nothing: passthrough, not a ratio.
      sparse = Enum.map_join(1..6, "\n", &"lib/a#{&1}.ex:#{&1}:  match")
      assert %{family: :search, method: :passthrough} = WouldCompress.estimate(sparse)

      # Several hits per file fold into heading form: the real size.
      dense =
        for file <- 1..20, hit <- 1..3 do
          "lib/deeply/nested/module_#{file}.ex:#{hit * 7}:    def call_#{hit}(conn), do: conn"
        end
        |> Enum.join("\n")

      assert %{family: :search, method: :measured} = estimate = WouldCompress.estimate(dense)
      assert estimate.bytes_after < estimate.bytes_before
      {:ok, folded} = Search.fold(dense)
      assert estimate.bytes_after == byte_size(folded)
    end

    test "text and objects pass through untouched" do
      assert %{family: :text, method: :passthrough} = WouldCompress.estimate("just some words")
      assert %{family: :json_object, method: :passthrough} = WouldCompress.estimate(~s({"a":1}))
    end
  end

  describe "compact/1 and decompact/1" do
    test "round-trip over the awkward cells" do
      rows = [
        %{
          "text" => "plain",
          "n" => 1,
          "f" => 1.5,
          "flag" => true,
          "maybe" => nil,
          "nested" => %{"a" => [1, 2], "b" => "x,y"},
          "mixed" => "a string"
        },
        %{
          "text" => "has, a comma",
          "n" => -2,
          "f" => 0.0,
          "flag" => false,
          "maybe" => nil,
          "nested" => %{"a" => [], "b" => nil},
          "mixed" => 42
        },
        %{
          "text" => ~s(has "quotes" and a\nnewline),
          "n" => 3,
          "f" => 2.0e10,
          "flag" => nil,
          "maybe" => nil,
          "nested" => %{},
          "mixed" => nil
        },
        %{
          "text" => "",
          "n" => 4,
          "f" => -0.25,
          "flag" => true,
          "maybe" => nil,
          "nested" => %{"deep" => %{"er" => [%{"x" => "\"q\""}]}},
          "mixed" => [true, "null"]
        },
        %{
          "text" => nil,
          "n" => 5,
          "f" => 1.0e-7,
          "flag" => false,
          "maybe" => nil,
          "nested" => %{"n" => "null"},
          "mixed" => %{"k" => false}
        }
      ]

      compacted = WouldCompress.compact(rows)

      assert String.starts_with?(
               compacted,
               "[5]{f:number,flag:boolean,maybe:null,mixed:mixed,n:number,nested:object,text:string}\n"
             )

      assert WouldCompress.decompact(compacted) == {:ok, rows}
    end

    test "a string column tells the empty string from null" do
      rows = [%{"s" => ""}, %{"s" => nil}, %{"s" => "null"}]
      assert WouldCompress.decompact(WouldCompress.compact(rows)) == {:ok, rows}
    end

    test "the header carries the row count and decompaction checks it" do
      rows = uniform_rows(3)
      compacted = WouldCompress.compact(rows)
      assert String.starts_with?(compacted, "[3]{")

      tampered = String.replace(compacted, "[3]{", "[4]{", global: false)
      assert WouldCompress.decompact(tampered) == :error
    end

    test "text that is not a rendering is an error, not a guess" do
      assert WouldCompress.decompact("not a header") == :error
      assert WouldCompress.decompact("[1]{a:string}\n\"unterminated") == :error
    end
  end

  describe "report/2" do
    setup do
      on_exit(fn -> Observe.sync() end)
      # The sandbox rolls price rows back from Postgres but not from the
      # pricing ETS snapshot; clear whatever an earlier test left behind.
      :ok = Table.refresh()
      :ok
    end

    test "a re-sent uniform array counts once as a block and twice as a resend" do
      tool_output = Jason.encode!(uniform_rows(40))
      assert byte_size(tool_output) >= 2_048

      price_model!()
      settle_conversation!(tool_output)

      report =
        WouldCompress.report(
          DateTime.add(DateTime.utc_now(), -3600, :second),
          DateTime.add(DateTime.utc_now(), 60, :second)
        )

      assert report.omitted == 0
      [priced, unpriced] = report.slices

      assert priced.slice == :priced
      assert priced.blocks == 1
      assert priced.eligible_blocks == 1
      assert priced.resends == 2
      assert priced.bytes_before == 2 * byte_size(tool_output)
      assert priced.bytes_after < priced.bytes_before
      assert priced.tokens_saved_estimate > 0

      # The second send sat under the provider's frozen floor, so its saving
      # is weighted at the cache-read tier: strictly less than the unweighted
      # figure, strictly more than the first send alone.
      assert priced.tokens_saved_tier_weighted < priced.tokens_saved_estimate
      assert priced.tokens_saved_tier_weighted > div(priced.tokens_saved_estimate, 2)
      assert priced.tier_weight_unknown_resends == 0

      assert %{json_array: family} = priced.families
      assert family.blocks == 1
      assert family.resends == 2
      assert family.bytes_before == priced.bytes_before
      assert family.bytes_after == priced.bytes_after

      assert unpriced.slice == :unpriced
      assert unpriced.blocks == 0
      assert unpriced.resends == 0
    end

    test "0.1x read pricing weights a cached re-send at one tenth" do
      price_model!("0.10")
      settle_conversation!(Jason.encode!(uniform_rows(40)))

      [priced, _unpriced] = report_window().slices
      # Two sends of the same saving; the second sat under the frozen floor.
      unit = priced.tokens_saved_estimate / 2

      assert_in_delta priced.tokens_saved_tier_weighted, unit * 1.1, 1.0
      assert priced.tier_weight_unknown_resends == 0
    end

    test "0.05x read pricing weights a cached re-send at one twentieth, not one tenth" do
      price_model!("0.05")
      settle_conversation!(Jason.encode!(uniform_rows(40)))

      [priced, _unpriced] = report_window().slices
      unit = priced.tokens_saved_estimate / 2

      assert_in_delta priced.tokens_saved_tier_weighted, unit * 1.05, 1.0
      assert priced.tokens_saved_tier_weighted < unit * 1.1 - 1
      assert priced.tier_weight_unknown_resends == 0
    end

    test "a cached re-send uses the request's weighted rate across marginal bands" do
      price_model!()
      settle_conversation!(Jason.encode!(uniform_rows(40)))

      request =
        Repo.one!(
          from r in RequestRecord,
            where: not is_nil(r.frozen_floor_message_index) and r.frozen_floor_message_index > 0
        )

      input = [
        %{"usage_type" => "input", "tokens" => 500, "usd" => "0.001"},
        %{"usage_type" => "input", "tokens" => 500, "usd" => "0.003"}
      ]

      read = %{"usage_type" => "cache_read", "tokens" => 1_000, "usd" => "0.0004"}

      Repo.update_all(from(r in RequestRecord, where: r.id == ^request.id),
        set: [cost_line_items: [read | input]]
      )

      [priced, _] = report_window().slices
      unit = priced.tokens_saved_estimate / 2
      assert unit > 0
      assert_in_delta priced.tokens_saved_tier_weighted, unit * 1.1, 1.0
      assert priced.tier_weight_unknown_resends == 0
    end

    test "with no usable price the ratio is unknown: cached re-sends are excluded, not weighted" do
      # No pricing rows: both requests settle UNPRICED with no cost lines, so
      # there is no ratio to apply and none is invented.
      settle_conversation!(Jason.encode!(uniform_rows(40)))

      [_priced, unpriced] = report_window().slices

      assert unpriced.resends == 2
      assert unpriced.tier_weight_unknown_resends == 1
      # Only the first (uncached) send is counted in the weighted figure.
      assert_in_delta unpriced.tokens_saved_tier_weighted, unpriced.tokens_saved_estimate / 2, 1.0
    end

    test "an unpriced leg lands in its own slice, and a block under the floors is never estimated" do
      # No pricing rows for the model: both requests settle UNPRICED. The
      # sibling test prices this model, and the sandbox rolls its rows back
      # from Postgres but not from the pricing ETS snapshot — so when that
      # test ran first, this one saw a priced model and failed on the seed.
      # Reloading the snapshot from the sandbox's view clears the leak.
      :ok = Table.refresh()
      settle_conversation!(Jason.encode!(uniform_rows(1)))

      report =
        WouldCompress.report(
          DateTime.add(DateTime.utc_now(), -3600, :second),
          DateTime.add(DateTime.utc_now(), 60, :second)
        )

      [priced, unpriced] = report.slices

      assert priced.blocks == 0

      assert unpriced.blocks == 1
      assert unpriced.eligible_blocks == 0
      assert unpriced.resends == 0
      assert unpriced.bytes_before == 0
      assert unpriced.families == %{}
    end
  end

  defp report_window do
    WouldCompress.report(
      DateTime.add(DateTime.utc_now(), -3600, :second),
      DateTime.add(DateTime.utc_now(), 60, :second)
    )
  end

  # Input is $1.00/M. Cache read is `read_price`: "0.10" is a 0.1x model,
  # "0.05" a 0.05x one (current Claude Opus/Sonnet 5.5 pricing).
  defp price_model!(read_price \\ "0.10") do
    {:ok, _count} =
      Table.put_rows(
        for usage_type <- ["input", "output", "cache_read", "cache_write_1h"] do
          %{
            pattern: @model,
            usage_type: usage_type,
            usd_per_million:
              Decimal.new(if usage_type == "cache_read", do: read_price, else: "1.00"),
            effective_from: ~U[2026-01-01 00:00:00Z],
            provenance: "catalog"
          }
        end
      )

    :ok
  end

  defp settle!(attrs) do
    base = %Envelope{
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
      backend_id: "would-compress-backend",
      session: %{
        id: "would-compress-#{System.unique_integer([:positive])}",
        agent_id: nil,
        parent: nil,
        source: "client_header"
      },
      egress_path: :passthrough
    }

    Observe.emit(struct!(base, attrs))
  end

  # Two requests in one conversation: the first carries a tool result, the
  # second re-sends it with two more messages behind it. A large cache read
  # on the second puts its frozen floor at the trailing message, so the
  # re-sent tool result sits inside the cached prefix.
  defp settle_conversation!(tool_output) do
    prefix = [
      %{"role" => "user", "content" => "list the items"},
      %{
        "role" => "assistant",
        "content" => [
          %{"type" => "tool_use", "id" => "toolu_1", "name" => "list_items", "input" => %{}}
        ]
      },
      %{
        "role" => "user",
        "content" => [
          %{"type" => "tool_result", "tool_use_id" => "toolu_1", "content" => tool_output}
        ]
      }
    ]

    settle!(
      request_body: Jason.encode!(%{"model" => @model, "messages" => prefix}),
      usage_override: %{"input_tokens" => 2_000, "output_tokens" => 20}
    )

    Observe.sync()
    run_derivation!()

    tail = [
      %{"role" => "assistant", "content" => "forty items"},
      %{"role" => "user", "content" => "thanks, next"}
    ]

    settle!(
      request_body: Jason.encode!(%{"model" => @model, "messages" => prefix ++ tail}),
      usage_override: %{
        "input_tokens" => 20,
        "output_tokens" => 10,
        "cache_read_tokens" => 100_000
      }
    )

    Observe.sync()
    run_derivation!()
  end

  # `config/test.exs` sets Oban to :manual, so derivation has to be driven.
  defp run_derivation! do
    Oban.Testing.with_testing_mode(:inline, fn ->
      Repo.all(
        from r in RequestRecord, where: is_nil(r.derived_at), select: type(r.id, Ecto.UUID)
      )
      |> Enum.each(&Derive.enqueue/1)
    end)
  end
end
