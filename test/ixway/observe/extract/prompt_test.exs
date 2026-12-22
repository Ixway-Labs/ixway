defmodule Ixway.Observe.Extract.PromptTest do
  @moduledoc """
  The labeling prompt and the tolerant parse.

  The instructions are a pure function of the versioned taxonomy — every
  offered name comes from `Taxonomy`, `unknown` is never offered — and the
  parse is deliberately forgiving about *transport* (fences, prose around the
  JSON) while strict about *shape* (a map or nothing): normalization of the
  values is the changesets' job, never the parser's.
  """

  use ExUnit.Case, async: true

  alias Ixway.Observe.Extract.{Prompt, Taxonomy}

  describe "instructions/0" do
    test "offers every taxonomy entry by name, and never offers unknown" do
      instructions = Prompt.instructions()

      for %{name: name} <- Taxonomy.activities(), do: assert(instructions =~ name)
      for %{name: name} <- Taxonomy.domains(), do: assert(instructions =~ name)
      for %{name: name} <- Taxonomy.work_product_kinds(), do: assert(instructions =~ name)

      refute instructions =~ "unknown"
    end

    test "carries the evidence rule: confirm candidates, never invent hard kinds" do
      instructions = Prompt.instructions()

      assert instructions =~ "## products"
      assert instructions =~ "Never invent"
    end
  end

  describe "call_instructions/0" do
    test "asks for the summary-only shape and no categories — nothing invites drift" do
      instructions = Prompt.call_instructions()

      assert instructions =~ ~s({"summary": "..."})
      refute instructions =~ "activity"
      refute instructions =~ "domain"
      refute instructions =~ "work_products"
    end
  end

  describe "parse/1" do
    test "accepts a bare JSON object" do
      assert {:ok, %{"summary" => "did the thing"}} =
               Prompt.parse(~s({"summary": "did the thing"}))
    end

    test "accepts a fenced JSON object with prose around it" do
      text = """
      Here is the label you asked for:

      ```json
      {"summary": "fixed the flaky test", "activity": "fix"}
      ```

      Let me know if you need anything else!
      """

      assert {:ok, %{"summary" => "fixed the flaky test", "activity" => "fix"}} =
               Prompt.parse(text)
    end

    test "refuses text with no JSON object in it" do
      assert {:error, :unparseable_label} = Prompt.parse("I could not label this turn.")
    end

    test "refuses JSON that is not an object" do
      assert {:error, :unparseable_label} = Prompt.parse(~s(["a", "list"]))
      assert {:error, :unparseable_label} = Prompt.parse("42")
    end

    test "refuses non-binary input" do
      assert {:error, :unparseable_label} = Prompt.parse(nil)
    end
  end
end
