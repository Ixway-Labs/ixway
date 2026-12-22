defmodule Ixway.Observe.Outputs.LinkTest do
  @moduledoc """
  `work_products.output_id` (ADR-0067 slice 2): the label's view points at
  the durable output by sha, URL, call or path, never by invention; the
  labeler's title lands on an untitled output under Tier 2 only; and a
  second pass writes nothing.
  """

  use Ixway.DataCase, async: false

  alias Ixway.ExtractStubBackend
  alias Ixway.Observe.Extract.{Labeler, TurnInsight, WorkProduct}
  alias Ixway.Observe.Output
  alias Ixway.Observe.Outputs.Link
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.OutputsCorpus

  @digest "ixway.turn-digest.v1\n\n## user\nship it\n\n## calls\n(none)\n\n## final\ndone\n"

  setup do
    OutputsCorpus.seed_and_derive()

    commit = Repo.one!(from o in Output, where: o.locator == "0123abc")
    quiet = Repo.one!(from o in Output, where: o.locator == "0123abd")
    written = Repo.one!(from o in Output, where: o.kind == "file")
    pr = Repo.one!(from o in Output, where: o.kind == "pull_request")

    # The synthetic session is one user turn: every output hangs off it.
    assert commit.turn_id == pr.turn_id

    %{turn_id: commit.turn_id, commit: commit, quiet: quiet, written: written, pr: pr}
  end

  describe "link_turn/1" do
    test "links each kind by its own evidence and stays put on a second pass", ctx do
      insight = seed_insight(ctx.turn_id)

      by_sha = seed_product(insight, ctx.turn_id, "commit", %{"sha" => "0123abc"})

      by_call =
        seed_product(insight, ctx.turn_id, "commit", %{"command" => "git commit -q -m x"},
          tool_call_id: ctx.quiet.tool_call_id
        )

      by_url =
        seed_product(insight, ctx.turn_id, "pull_request", %{
          "url" => "https://github.com/example/repo/pull/1"
        })

      by_path =
        seed_product(insight, ctx.turn_id, "code_change", %{
          "paths" => ["/Users/someone/code/example/lib/example/outputs.ex"]
        })

      aggregate =
        seed_product(insight, ctx.turn_id, "code_change", %{"paths" => ["a.ex", "b.ex"]})

      nominated =
        seed_product(insight, ctx.turn_id, "document", %{"path" => "lib/example/outputs.ex"})

      unnominated = seed_product(insight, ctx.turn_id, "document", %{})

      assert %{products: 7, linked: 5} = Link.link_turn(ctx.turn_id)

      assert output_id(by_sha) == ctx.commit.id
      assert output_id(by_call) == ctx.quiet.id
      assert output_id(by_url) == ctx.pr.id
      assert output_id(by_path) == ctx.written.id
      assert output_id(nominated) == ctx.written.id
      # Several files are several outputs; one key cannot say so.
      assert output_id(aggregate) == nil
      # No nomination and no prose file at the turn: nothing to stand in.
      assert output_id(unnominated) == nil

      assert %{products: 7, linked: 0, titled: 0} = Link.link_turn(ctx.turn_id)
    end

    test "a command-only commit with no call links to the turn's one commit, else nothing", ctx do
      insight = seed_insight(ctx.turn_id)
      product = seed_product(insight, ctx.turn_id, "commit", %{"command" => "git commit -q"})

      # Two commits at the turn: ambiguous, so unlinked.
      assert %{linked: 0} = Link.link_turn(ctx.turn_id)
      assert output_id(product) == nil

      Repo.delete!(ctx.quiet)
      assert %{linked: 1} = Link.link_turn(ctx.turn_id)
      assert output_id(product) == ctx.commit.id
    end

    test "a confirmed product's title lands on an untitled output under Tier 2 only", ctx do
      Repo.update_all(from(o in Output, where: o.id == ^ctx.quiet.id), set: [title: nil])
      insight = seed_insight(ctx.turn_id)

      product =
        seed_product(insight, ctx.turn_id, "commit", %{"sha" => "0123abd"},
          source: "confirmed",
          title: "chore: the follow-up, as the model read it"
        )

      {:ok, _setting} = Settings.put("outputs.free_text", false)
      on_exit(fn -> :ets.delete(SettingsCache.table(), "outputs.free_text") end)

      assert %{linked: 1, titled: 0} = Link.link_turn(ctx.turn_id)
      assert Repo.get!(Output, ctx.quiet.id).title == nil

      {:ok, _setting} = Settings.put("outputs.free_text", true)
      assert %{linked: 0, titled: 1} = Link.link_turn(ctx.turn_id)

      titled = Repo.get!(Output, ctx.quiet.id)
      assert titled.title == "chore: the follow-up, as the model read it"
      assert titled.evidence["title_source"] == "labeler"

      # A title the parsers read is never overwritten.
      assert Repo.get!(Output, ctx.commit.id).title == "feat: outputs"
      assert output_id(product) == ctx.quiet.id
    end

    test "a file output stored as a home-scrubbed absolute path still links by its path", ctx do
      # Without the environment block naming the checkout, the parsers keep
      # the whole path with the home prefix scrubbed — most file outputs on
      # real traffic read that way.
      Repo.update_all(from(o in Output, where: o.id == ^ctx.written.id),
        set: [locator: "~/code/example/lib/example/outputs.ex", workspace: nil]
      )

      insight = seed_insight(ctx.turn_id)

      product =
        seed_product(insight, ctx.turn_id, "code_change", %{
          "paths" => ["/Users/someone/code/example/lib/example/outputs.ex"]
        })

      assert %{linked: 1} = Link.link_turn(ctx.turn_id)
      assert output_id(product) == ctx.written.id
    end

    test "a document nominated at a prose path the turn never wrote stays unlinked", ctx do
      insight = seed_insight(ctx.turn_id)
      product = seed_product(insight, ctx.turn_id, "document", %{"path" => "docs/invented.md"})

      assert %{linked: 0} = Link.link_turn(ctx.turn_id)
      assert output_id(product) == nil
    end
  end

  describe "relink/0" do
    test "links history across turns without a backend and reports what it did", ctx do
      insight = seed_insight(ctx.turn_id)
      product = seed_product(insight, ctx.turn_id, "commit", %{"sha" => "0123abc"})
      _unanchored = seed_product(insight, nil, "commit", %{"sha" => "0123abc"})

      assert %{products: 1, linked: 1, titled: 0} = Link.relink()
      assert output_id(product) == ctx.commit.id
    end
  end

  describe "the labeler" do
    test "links the products it writes to the turn's outputs", ctx do
      Process.put(
        :extract_stub_response,
        {:ok,
         %{
           label: %{
             "summary" => "shipped the outputs slice",
             "activity" => "implement",
             "domain" => "software",
             "keywords" => [],
             "work_products" => [
               %{"kind" => "commit", "title" => "feat: outputs"},
               %{"kind" => "pull_request", "title" => "feat: outputs"},
               %{
                 "kind" => "document",
                 "title" => "the module",
                 "path" => "lib/example/outputs.ex"
               }
             ]
           },
           model_id: "stub-model-v1"
         }}
      )

      candidates = [
        %{kind: "commit", refs: %{"sha" => "0123abc"}, tool_call_id: ctx.commit.tool_call_id},
        %{
          kind: "pull_request",
          refs: %{"url" => "https://github.com/example/repo/pull/1"},
          tool_call_id: ctx.pr.tool_call_id
        }
      ]

      assert {:ok, insight} =
               Labeler.label_turn(ExtractStubBackend, %{
                 digest: @digest,
                 turn_id: ctx.turn_id,
                 candidates: candidates
               })

      products =
        Repo.all(from wp in WorkProduct, where: wp.turn_insight_id == ^insight.id)
        |> Map.new(&{&1.kind, &1})

      assert products["commit"].output_id == ctx.commit.id
      assert products["pull_request"].output_id == ctx.pr.id
      assert products["document"].refs == %{"path" => "lib/example/outputs.ex"}
      assert products["document"].output_id == ctx.written.id
    end
  end

  defp output_id(product) do
    Repo.one!(from wp in WorkProduct, where: wp.id == ^product.id, select: wp.output_id)
  end

  defp seed_insight(turn_id) do
    Repo.insert!(
      TurnInsight.changeset(%TurnInsight{}, %{
        digest_hash: :crypto.hash(:sha256, "seeded-#{turn_id}-#{System.unique_integer()}"),
        summary: "seeded",
        activity: "implement",
        domain: "software",
        keywords: [],
        model_id: "test",
        backend_id: "test"
      })
    )
  end

  defp seed_product(insight, turn_id, kind, refs, opts \\ []) do
    Repo.insert!(
      WorkProduct.changeset(
        %WorkProduct{
          turn_insight_id: insight.id,
          turn_id: turn_id,
          tool_call_id: Keyword.get(opts, :tool_call_id)
        },
        %{
          kind: kind,
          title: Keyword.get(opts, :title, kind),
          source: Keyword.get(opts, :source, "deterministic"),
          refs: refs
        }
      )
    )
  end
end
