defmodule Ixway.Observe.Extract.LabelerTest do
  @moduledoc """
  The labeling contract (ADR-0030): digest in,
  normalized persisted row out, tested entirely against a stub backend —
  live label quality belongs to the held-out evaluation, not ExUnit.

  The contract's teeth are in reconciliation. Detector candidates are
  authoritative for existence: the model may title and describe them
  (`confirmed`) but an unconfirmed candidate still persists
  (`deterministic`), and a hard kind the model invents without one is
  refused. Soft kinds only the model can see land as `llm`. And the memo
  discipline: relabeling the same digest replaces the row's label in place —
  same `id`, same `digest_hash`, products swapped, never duplicated.
  """

  use Ixway.DataCase, async: true

  alias Ixway.ExtractStubBackend
  alias Ixway.Observe.Extract.{CallInsight, Digest, Labeler, Taxonomy, TurnInsight, WorkProduct}

  @digest "ixway.turn-digest.v1\n\n## user\nfix the flaky login test\n\n## calls\n(none)\n\n## final\ndone\n"

  @call_digest ~s(ixway.call-digest.v1\n\n## call\nBash ok\n\n## input\n{"command":"mix test"}\n\n## output\n0 failures\n)

  describe "label_turn/2" do
    test "a stub-labeled turn persists a constraint-clean row" do
      Process.put(
        :extract_stub_response,
        {:ok,
         %{
           label: %{
             "summary" => "  fixed the flaky login test  ",
             "activity" => " FIX ",
             "domain" => "warp-drive",
             "keywords" => ["Flaky Test", "login", "not a keyword!!", 7],
             "work_products" => []
           },
           model_id: "stub-model-v1"
         }}
      )

      assert {:ok, %TurnInsight{} = insight} =
               Labeler.label_turn(ExtractStubBackend, %{digest: @digest, candidates: []})

      persisted = Repo.get!(TurnInsight, insight.id)
      assert persisted.digest_hash == Digest.hash(@digest)
      assert persisted.summary == "fixed the flaky login test"
      assert persisted.activity == "fix"
      assert persisted.domain == "unknown"
      assert persisted.keywords == ["flaky-test", "login"]
      assert persisted.model_id == "stub-model-v1"
      assert persisted.backend_id == "stub"
      assert persisted.taxonomy_version == Taxonomy.version()
    end

    test "a hard kind without a detector candidate is refused, never the row" do
      Process.put(
        :extract_stub_response,
        {:ok,
         %{
           label: %{
             "summary" => "committed the fix",
             "activity" => "fix",
             "domain" => "software",
             "keywords" => [],
             "work_products" => [
               %{"kind" => "commit", "title" => "an invented commit"},
               %{"kind" => "answer", "title" => "explained the failure"}
             ]
           },
           model_id: "stub-model-v1"
         }}
      )

      assert {:ok, insight} =
               Labeler.label_turn(ExtractStubBackend, %{digest: @digest, candidates: []})

      products = Repo.all(from wp in WorkProduct, where: wp.turn_insight_id == ^insight.id)

      assert [%WorkProduct{kind: "answer", source: "llm"}] = products
      refute Enum.any?(products, &(&1.kind == "commit"))
    end

    test "a hard kind matching a candidate is confirmed and keeps the candidate's evidence" do
      Process.put(
        :extract_stub_response,
        {:ok,
         %{
           label: %{
             "summary" => "committed the fix",
             "activity" => "fix",
             "domain" => "software",
             "keywords" => [],
             "work_products" => [
               %{
                 "kind" => "commit",
                 "title" => "fix flaky login test",
                 "detail" => "one retry removed"
               }
             ]
           },
           model_id: "stub-model-v1"
         }}
      )

      candidate = %{kind: "commit", refs: %{"sha" => "abc123"}}

      assert {:ok, insight} =
               Labeler.label_turn(ExtractStubBackend, %{digest: @digest, candidates: [candidate]})

      assert [product] =
               Repo.all(from wp in WorkProduct, where: wp.turn_insight_id == ^insight.id)

      assert product.kind == "commit"
      assert product.source == "confirmed"
      assert product.title == "fix flaky login test"
      assert product.detail == "one retry removed"
      assert product.refs == %{"sha" => "abc123"}
    end

    test "an unconfirmed candidate still persists — detectors are authoritative for existence" do
      candidate = %{kind: "test_run", title: "mix test", refs: %{"outcome" => "green"}}

      assert {:ok, insight} =
               Labeler.label_turn(ExtractStubBackend, %{digest: @digest, candidates: [candidate]})

      assert [product] =
               Repo.all(from wp in WorkProduct, where: wp.turn_insight_id == ^insight.id)

      assert product.kind == "test_run"
      assert product.source == "deterministic"
      assert product.title == "mix test"
      assert product.refs == %{"outcome" => "green"}
    end

    test "an off-list kind is dropped, never the row" do
      Process.put(
        :extract_stub_response,
        {:ok,
         %{
           label: %{
             "summary" => "did a thing",
             "activity" => "other",
             "domain" => "other",
             "keywords" => [],
             "work_products" => [%{"kind" => "sonnet-poem", "title" => "ode to CI"}]
           },
           model_id: "stub-model-v1"
         }}
      )

      assert {:ok, insight} =
               Labeler.label_turn(ExtractStubBackend, %{digest: @digest, candidates: []})

      assert Repo.all(from wp in WorkProduct, where: wp.turn_insight_id == ^insight.id) == []
    end

    test "relabeling the same digest replaces the label in place, never duplicates" do
      assert {:ok, first} =
               Labeler.label_turn(ExtractStubBackend, %{
                 digest: @digest,
                 candidates: [%{kind: "test_run"}]
               })

      Process.put(
        :extract_stub_response,
        {:ok,
         %{
           label: %{
             "summary" => "a second opinion",
             "activity" => "test",
             "domain" => "software",
             "keywords" => ["second"],
             "work_products" => []
           },
           model_id: "stub-model-v2"
         }}
      )

      assert {:ok, second} =
               Labeler.label_turn(ExtractStubBackend, %{digest: @digest, candidates: []})

      assert second.id == first.id
      assert [persisted] = Repo.all(TurnInsight)
      assert persisted.summary == "a second opinion"
      assert persisted.model_id == "stub-model-v2"

      assert Repo.all(WorkProduct) == []
    end

    test "a backend error persists nothing" do
      Process.put(:extract_stub_response, {:error, :backend_down})

      assert {:error, :backend_down} =
               Labeler.label_turn(ExtractStubBackend, %{digest: @digest, candidates: []})

      assert Repo.all(TurnInsight) == []
      assert Repo.all(WorkProduct) == []
    end

    test "an unusable label fails the row loudly rather than persisting junk" do
      Process.put(
        :extract_stub_response,
        {:ok, %{label: %{"summary" => "", "activity" => "fix"}, model_id: "stub-model-v1"}}
      )

      assert {:error, %Ecto.Changeset{} = changeset} =
               Labeler.label_turn(ExtractStubBackend, %{digest: @digest, candidates: []})

      assert Keyword.has_key?(changeset.errors, :summary)
      assert Repo.all(TurnInsight) == []
    end
  end

  describe "label_call/2" do
    test "a stub-labeled call persists a constraint-clean row" do
      assert {:ok, %CallInsight{} = insight} =
               Labeler.label_call(ExtractStubBackend, %{digest: @call_digest})

      persisted = Repo.get!(CallInsight, insight.id)
      assert persisted.digest_hash == Digest.hash(@call_digest)
      assert persisted.summary == "listed the failing tests"
      assert persisted.model_id == "stub-model-v1"
      assert persisted.backend_id == "stub"
      assert persisted.taxonomy_version == Taxonomy.version()
    end

    test "relabeling the same digest replaces the label in place — never a duplicate" do
      {:ok, first} =
        Labeler.label_call(ExtractStubBackend, %{digest: @call_digest})

      Process.put(
        :extract_stub_call_response,
        {:ok, %{label: %{"summary" => "re-ran the suite"}, model_id: "stub-model-v2"}}
      )

      {:ok, second} =
        Labeler.label_call(ExtractStubBackend, %{digest: @call_digest})

      assert second.id == first.id
      assert Repo.aggregate(CallInsight, :count) == 1
      assert Repo.get!(CallInsight, first.id).summary == "re-ran the suite"
      assert Repo.get!(CallInsight, first.id).model_id == "stub-model-v2"
    end

    test "a backend failure passes through untouched — the worker's backoff keys off it" do
      Process.put(:extract_stub_call_response, {:error, {:rate_limited, 17}})

      assert {:error, {:rate_limited, 17}} =
               Labeler.label_call(ExtractStubBackend, %{digest: @call_digest})

      assert Repo.all(CallInsight) == []
    end

    test "an unusable label fails the row loudly rather than persisting junk" do
      Process.put(
        :extract_stub_call_response,
        {:ok, %{label: %{"summary" => ""}, model_id: "stub-model-v1"}}
      )

      assert {:error, %Ecto.Changeset{} = changeset} =
               Labeler.label_call(ExtractStubBackend, %{digest: @call_digest})

      assert Keyword.has_key?(changeset.errors, :summary)
      assert Repo.all(CallInsight) == []
    end
  end

  describe "reconcile_work_products/2" do
    test "consumes each candidate at most once" do
      proposed = [
        %{"kind" => "commit", "title" => "first"},
        %{"kind" => "commit", "title" => "second"}
      ]

      candidates = [%{kind: "commit", refs: %{"sha" => "abc123"}}]

      assert [%{title: "first", source: "confirmed"}] =
               Labeler.reconcile_work_products(proposed, candidates)
    end
  end
end
