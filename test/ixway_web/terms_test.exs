defmodule IxwayWeb.TermsTest do
  @moduledoc """
  What a stored token reads as, and what it means.

  The two properties worth pinning are that the *value* never moves — this
  module only ever produces display text — and that a definition is keyed by
  axis, because several tokens appear on more than one axis with different
  meanings.
  """

  use ExUnit.Case, async: true

  alias Ixway.Observe.{Composition, Extract.Taxonomy, RequestOutcome}
  alias Ixway.Query.{Model, Spec}
  alias IxwayWeb.Terms

  describe "cost basis" do
    test "names how a cost was arrived at, with the catalogue as the unset default" do
      assert Terms.label(:cost_basis, nil) == "Catalogue price"

      assert Terms.label(:cost_basis, "subscription_unallocated") ==
               "Subscription, not split per request"

      assert Terms.label(:cost_basis, "catalog_partial") == "Catalogue floor, partly unmetered"
      assert Terms.label(:cost_basis, "amortized_observed") == "Local hardware, amortized"
    end

    test "a request's label reads its whole row, so unpriced and override differ" do
      assert Terms.cost_basis_label(%{cost_basis: nil, unpriced: true, cost_provenance: nil}) ==
               "No price matched"

      assert Terms.cost_basis_label(%{
               cost_basis: nil,
               unpriced: false,
               cost_provenance: "override"
             }) ==
               "Override price"

      assert Terms.cost_basis_label(%{
               cost_basis: nil,
               unpriced: false,
               cost_provenance: "catalog"
             }) ==
               "Catalogue price"

      assert Terms.cost_basis_label(%{
               cost_basis: nil,
               unpriced: false,
               cost_provenance: "local_default"
             }) == "$0.00 local default, before the pricing policy"

      assert Terms.cost_basis_label(%{cost_basis: "policy_zero", unpriced: false}) ==
               "$0.00 by pricing policy"
    end

    test "a basis it does not know is humanized, never dropped" do
      assert Terms.label(:cost_basis, "brand_new_basis") == "Brand new basis"
    end
  end

  describe "humanize" do
    test "an underscored token reads as a phrase" do
      assert Terms.humanize("pull_request") == "Pull request"
      assert Terms.humanize("code_change") == "Code change"
      assert Terms.humanize("one_shot") == "One shot"
    end

    test "an initialism shouts wherever it falls in the token" do
      assert Terms.humanize("ok") == "OK"
      assert Terms.humanize("oss_default") == "OSS default"
      assert Terms.humanize("diverted_slo") == "Diverted SLO"
      assert Terms.humanize("json_array") == "JSON array"
    end

    test "a single word is capitalized and nothing else changes" do
      assert Terms.humanize("commit") == "Commit"
      assert Terms.humanize("delivered") == "Delivered"
    end

    test "nil renders as nothing, so a cell that may be unlabeled needs no guard" do
      assert Terms.humanize(nil) == ""
    end

    test "every stored value of every closed axis survives the round trip" do
      # The label is display only: it must never be empty, and it must never
      # be mistaken for the value — the token is what a filter still posts.
      for names <- [
            Taxonomy.activity_names(),
            Taxonomy.domain_names(),
            Taxonomy.archetype_names(),
            Taxonomy.outcome_names(),
            Taxonomy.kind_names()
          ],
          value <- names do
        assert Terms.humanize(value) != ""
        refute Terms.humanize(value) =~ "_"
      end
    end
  end

  describe "definition" do
    test "is the taxonomy's own words, not a second gloss" do
      assert Terms.definition(:archetype, "debug_loop") ==
               "repeated diagnose, change, verify cycles"
    end

    test "a token on two axes gets the definition of the axis asked for" do
      activity = Terms.definition(:activity, "review")
      kind = Terms.definition(:work_product_kind, "review")

      assert activity == "evaluate existing work and render judgment or feedback"
      assert kind == "a delivered evaluation of existing work"
      refute activity == kind
    end

    test "`other` means something different on each axis it appears on" do
      definitions =
        for axis <- [:activity, :domain, :archetype, :work_product_kind],
            do: Terms.definition(axis, "other")

      refute Enum.any?(definitions, &is_nil/1)
      assert length(Enum.uniq(definitions)) == length(definitions)
    end

    test "`unknown` is defined as the degradation it is, on every axis" do
      # The taxonomy never offers it in a prompt, so it carries no entry of
      # its own — but it is stored, so a reader who meets one gets told what
      # it is rather than nothing.
      for axis <- [:activity, :domain, :archetype, :outcome] do
        assert Terms.definition(axis, "unknown") =~ "no label survived"
      end
    end

    test "an axis with no written definitions says so rather than guessing" do
      assert Terms.definition(:composition_bucket, "tool_defs") == nil
      assert Terms.definition(nil, "commit") == nil
    end

    test "a value the axis does not carry has no definition" do
      assert Terms.definition(:archetype, "not_an_archetype") == nil
    end
  end

  describe "glossary" do
    test "carries every value of an axis, in the axis's own order" do
      glossary = Terms.glossary(:archetype)

      assert length(glossary) == length(Taxonomy.archetypes())
      assert {"One shot", "a single exchange; the answer was the whole session"} in glossary
      assert [{"One shot", _} | _] = glossary
    end

    test "a request's outcome defines every value the filter offers, in its order" do
      glossary = Terms.glossary(:request_outcome)

      assert Enum.map(glossary, &elem(&1, 0)) ==
               Enum.map(RequestOutcome.values(), &Terms.label(:request_outcome, &1))

      assert Enum.all?(glossary, fn {_label, definition} -> definition not in [nil, ""] end)

      assert Terms.definition(:request_outcome, "refused") =~ "rate limit or budget"
      assert Terms.axis(Model.field(:requests, :outcome)) == :request_outcome
      # The routing attempt's outcome is a different closed list.
      assert Terms.axis(Model.field(:requests, :routing_outcome)) == nil
    end

    test "is empty for an axis with no definitions, which is how a control hides the button" do
      assert Terms.glossary(:composition_bucket) == []
      assert Terms.glossary(nil) == []
    end
  end

  describe "axis" do
    test "is read from the field's option source, not its name" do
      # Both fields are called `:kind`; only one is the taxonomy's.
      assert Terms.axis(Model.field(:sessions, :kind)) == :work_product_kind
      assert Terms.axis(Model.field(:outputs, :kind)) == nil
    end

    test "names the taxonomy axes and the composition buckets" do
      assert Terms.axis(Model.field(:turns, :activity)) == :activity
      assert Terms.axis(Model.field(:turns, :domain)) == :domain
      assert Terms.axis(Model.field(:sessions, :archetype)) == :archetype
      assert Terms.axis(Model.field(:sessions, :outcome)) == :outcome
      assert Terms.axis(Model.field(:attributions, :bucket)) == :composition_bucket
    end

    test "a field whose values are names rather than a closed list has no axis" do
      assert Terms.axis(Model.field(:spend, :model)) == nil
      assert Terms.axis(Model.field(:requests, :key)) == nil
    end
  end

  describe "label" do
    test "a composition bucket keeps the words the breakdown table prints" do
      # The chip and the table name the same bucket, so they say the same
      # thing: "Tool defs" beside a row reading "tool definitions" would
      # read as two different buckets.
      assert Terms.label(:composition_bucket, "tool_defs") == "tool definitions"

      assert Terms.label(:composition_bucket, "tool_defs") ==
               Composition.bucket_labels()["tool_defs"]
    end

    test "every bucket key the dimension offers has a label" do
      for key <- Composition.bucket_keys() do
        assert Terms.label(:composition_bucket, key) == Composition.bucket_labels()[key]
      end
    end

    test "falls back to humanizing a value the axis does not name" do
      assert Terms.label(:composition_bucket, "not_a_bucket") == "Not a bucket"
    end
  end

  describe "measure" do
    test "every measure has its one reader-facing name" do
      assert Terms.measure(:input) == "Input"
      assert Terms.measure(:uncached_input) == "Uncached input"
      assert Terms.measure(:cache_read) == "Cache read"
      assert Terms.measure(:cache_write) == "Cache write"
      assert Terms.measure(:output) == "Output"
      assert Terms.measure(:attributed_tokens) == "Attributed tokens"
      assert Terms.measure(:billed_tokens) == "Billed tokens"
      assert Terms.measure(:spend) == "Spend"
      assert Terms.measure(:cost) == "Cost"
      assert Terms.measure(:saved) == "Saved"
      assert Terms.measure(:avoidable) == "Avoidable"
      assert Terms.measure(:api_equivalent) == "API-equivalent"
      assert Terms.measure(:ttft) == "TTFT"
      assert Terms.measure(:duration) == "Duration"
      assert Terms.measure(:wait) == "Wait"
    end

    test "a list's time column has one name per list kind" do
      assert Terms.measure(:time) == "Time"
      assert Terms.measure(:last_activity) == "Last activity"
      assert Terms.measure_definition(:time) == nil
      assert Terms.measure_definition(:last_activity) == nil
    end

    test "an unknown measure is a programming error, not a blank label" do
      assert_raise KeyError, fn -> Terms.measure(:tokens) end
    end

    test "each token name has a one-line definition; Input is the total" do
      assert Terms.measure_definition(:input) ==
               "Uncached input plus cache reads and cache writes."

      for measure <-
            ~w(input uncached_input cache_read cache_write output attributed_tokens billed_tokens)a do
        definition = Terms.measure_definition(measure)
        assert is_binary(definition) and definition =~ ~r/\.$/, inspect(measure)
        refute definition =~ "\n", inspect(measure)
      end
    end

    test "each money name has a one-line definition; money not paid says so" do
      for measure <- ~w(spend cost saved avoidable api_equivalent)a do
        definition = Terms.measure_definition(measure)
        assert is_binary(definition) and definition =~ ~r/\.$/, inspect(measure)
        refute definition =~ "\n", inspect(measure)
      end

      assert Terms.measure_definition(:spend) =~ "paid"
      assert Terms.measure_definition(:cost) =~ "one session"
      assert Terms.measure_definition(:saved) =~ "declared baseline"
      assert Terms.measure_definition(:avoidable) =~ "Estimated"
      assert Terms.measure_definition(:api_equivalent) =~ "list API price"

      for measure <- ~w(saved avoidable api_equivalent)a do
        assert Terms.measure_definition(measure) =~ ~r/\bnot\b/, inspect(measure)
      end
    end

    test "measures without a definition here return nil" do
      for measure <- ~w(ttft duration wait)a do
        assert Terms.measure_definition(measure) == nil
      end

      assert_raise FunctionClauseError, fn -> Terms.measure_definition(:tokens) end
    end
  end

  describe "Data Explorer labels" do
    test "every published entity and measure has a reader-facing name, never its schema name" do
      for entity <- Model.published() do
        refute Terms.query_entity(entity) =~ "_"

        for measure <- Model.measures(entity) do
          label = Terms.query_measure(entity, measure.name)
          refute label =~ "_", "#{entity}.#{measure.name} reads #{label}"
        end
      end
    end

    test "an aggregate reads as the measure and its statistic" do
      assert Terms.query_aggregate(:requests, :sum, :cost_usd) == "Spend"
      assert Terms.query_aggregate(:requests, :avg, :cost_usd) == "Cost mean"
      assert Terms.query_aggregate(:requests, :p95, :ttft_ms) == "TTFT p95"
      assert Terms.query_aggregate(:requests, :sum, :total_input_tokens) == "Input"
      assert Terms.query_aggregate(:requests, :count, nil) == "Requests"
      assert Terms.query_aggregate(:requests, :error_rate, :error_rate) == "Error rate"
    end

    test "a measure that differs from its entity's list is named and defined for what it is" do
      assert Terms.query_measure(:turns, :request_cost_usd) == "Opening request cost"
      assert Terms.query_measure_definition(:turns, :request_cost_usd) =~ "Turns list"
      assert Terms.query_measure(:sessions, :tree_total_tokens) == "Attributed tokens, whole tree"
      assert Terms.query_measure_definition(:requests, :cost_usd) == nil
    end

    test "a title and a column header use the same names; the spec keeps its own" do
      {:ok, spec} =
        Spec.parse(%{
          "from" => "requests",
          "group_by" => ["model", %{"time" => "day"}],
          "aggregate" => [%{"sum" => "cost_usd"}, %{"count" => true}]
        })

      assert Terms.query_title(spec) == "Spend and requests by model and day"

      assert Terms.query_column(spec, %{kind: :measure, name: "sum_cost_usd"}) == "Spend"
      assert Terms.query_column(spec, %{kind: :time, name: "time"}) == "Time"

      assert Terms.query_column(spec, %{kind: :dimension, name: "model", field: :model}) ==
               "Model"

      assert Terms.query_column(spec, %{kind: :measure, name: "unpriced_cost_usd", coverage: "x"}) ==
               "Unpriced"
    end
  end

  describe "missing/1" do
    test "names each missing dimension value once" do
      assert Terms.missing(:model) == "Unknown model"
      assert Terms.missing(:backend) == "Unknown backend"
      assert Terms.missing(:repository) == "No repository"
      assert Terms.missing(:person) == "Unattributed"
      assert Terms.missing(:owner) == "No owner"
      assert Terms.missing(:purpose) == "Unlabeled traffic"
    end

    test "a dimension without a label raises" do
      assert_raise KeyError, fn -> Terms.missing(:nonsense) end
    end
  end

  describe "usage_type_label/1" do
    test "reads a stored meter in the reader's word" do
      assert Terms.usage_type_label("input") == "Uncached input"
      assert Terms.usage_type_label("cache_write_5m") == "Cache write, 5 min"
      assert Terms.usage_type_label("web_search") == "Web search"
      assert Terms.usage_type_label("batch_input") == "Batch input"
      assert Terms.usage_type_label(nil) == "—"
    end
  end
end
