defmodule Ixway.Billing.InvoiceTest do
  @moduledoc """
  The invoice reader the reconciliation page and `mix ixway.reconcile`
  share. The arithmetic is `ReconciliationTest`'s; this is what reaches it:
  a malformed export refused with its line rather than read as zeros, the
  quoting real exports use, and the prefills the page offers a reader to
  confirm.
  """

  use ExUnit.Case, async: true

  alias Ixway.Billing.Invoice

  @header "Model,Token type,Tokens,Cost (USD)"

  defp parse(csv, usage_types \\ %{}) do
    Invoice.from_csv(csv,
      provider: "p",
      from: ~U[2026-08-01 00:00:00Z],
      to: ~U[2026-09-01 00:00:00Z],
      columns: Invoice.default_columns(),
      usage_types: usage_types
    )
  end

  describe "a malformed file" do
    test "is refused when a row is narrower than the header, naming the line" do
      assert {:error, {:ragged_row, 3, 3, 4} = reason} =
               parse(@header <> "\nm,input,1000,1.00\nm,output,1000\n")

      assert Invoice.error_message(reason) == "Line 3 has 3 fields, but the header has 4."
    end

    test "is refused when a number cell is not a number, rather than read as zero" do
      assert {:error, {:bad_number, 2, "Tokens", "lots"} = reason} =
               parse(@header <> "\nm,input,lots,1.00\n")

      assert Invoice.error_message(reason) =~ ~s("lots" in the Tokens column is not a number)

      assert {:error, {:bad_number, 2, "Cost (USD)", "NaN"}} =
               parse(@header <> "\nm,input,1,NaN\n")
    end

    test "is refused when a quote never closes" do
      assert {:error, {:unterminated_quote, 2}} = parse(@header <> "\nm,\"input,1,1.00\n")
    end

    test "is refused when it is not UTF-8 text, instead of crashing the reader" do
      assert {:error, :not_utf8} = parse(<<0xFF, 0xFE, 0x00, 0x4D>>)
      assert Invoice.error_message(:not_utf8) =~ "UTF-8"
    end

    test "is refused when it holds nothing but blank lines" do
      assert {:error, :empty} = parse("\n\n  \n")
    end
  end

  describe "the reader" do
    test "keeps a quoted line break inside its field and counts lines from the file" do
      csv = @header <> "\n\"m\nx\",input,10,1.00\nm,output,bad,1.00\n"

      assert {:ok, %{rows: [{2, ["m\nx", "input", "10", "1.00"]}, {4, _second}]}} =
               Invoice.read_csv(csv)

      # The second record starts on line 4 because the first spans two.
      assert {:error, {:bad_number, 4, "Tokens", "bad"}} = parse(csv)
    end

    test "drops a spreadsheet's byte-order mark so the first column still matches" do
      assert {:ok, invoice} = parse(<<0xEF, 0xBB, 0xBF>> <> @header <> "\r\nm,input,10,1.00\r\n")
      assert [%{model: "m", usage_type: "input", tokens: 10}] = invoice.lines
    end

    test "reads separators, a dollar sign and an accountant's credit" do
      assert {:ok, invoice} =
               parse(@header <> "\nm,input,\"1,000\",$3.00\nm,output,,\"($0.50)\"\n")

      assert [first, credit] = invoice.lines
      assert first.tokens == 1000
      assert Decimal.equal?(first.usd, "3.00")
      # A blank count is zero, as on a credit row; a bracketed amount is negative.
      assert credit.tokens == 0
      assert Decimal.equal?(credit.usd, "-0.50")
      assert Decimal.equal?(invoice.total_usd, "2.50")
    end

    test "skips rows that are blank in every column" do
      assert {:ok, invoice} = parse(@header <> "\n,,,\nm,input,1,1.00\n")
      assert length(invoice.lines) == 1
    end
  end

  describe "the column choices" do
    test "lists a column's distinct values in the order they first appear" do
      {:ok, table} = Invoice.read_csv(@header <> "\nm,Output,1,1\nm,Input,1,1\nn,Output,1,1\n")

      assert Invoice.column_values(table, "Token type") == ["Output", "Input"]
      assert Invoice.column_values(table, "No such column") == []
    end

    test "prefers the default names, then names that say what a column holds" do
      assert Invoice.suggest_columns(["Model", "Token type", "Tokens", "Cost (USD)"]) ==
               Invoice.default_columns()

      assert Invoice.suggest_columns([
               "Date",
               "Model ID",
               "Usage type",
               "Quantity",
               "Amount (USD)"
             ]) ==
               [
                 model: "Model ID",
                 usage_type: "Usage type",
                 tokens: "Quantity",
                 usd: "Amount (USD)"
               ]
    end

    test "never offers one column for two roles, and leaves an unrecognized role empty" do
      assert Invoice.suggest_columns(["model", "tokens"]) ==
               [model: "model", usage_type: nil, tokens: "tokens", usd: nil]
    end
  end

  describe "usage-type suggestions" do
    test "map our own names and the plain labels" do
      assert Invoice.suggest_usage_type("Input") == "input"
      assert Invoice.suggest_usage_type("output_tokens") == "output"
      assert Invoice.suggest_usage_type("Cache Write 5m") == "cache_write_5m"
      assert Invoice.suggest_usage_type("cache_write_1h") == "cache_write_1h"
    end

    test "map a cache read however the provider spells it" do
      assert Invoice.suggest_usage_type("Prompt caching read") == "cache_read"
      assert Invoice.suggest_usage_type("cache_read_input_tokens") == "cache_read"
      assert Invoice.suggest_usage_type("Cached input") == "cache_read"
    end

    test "map a cache write only when it names its duration" do
      assert Invoice.suggest_usage_type("Prompt caching write (1 hour)") == "cache_write_1h"
      assert Invoice.suggest_usage_type("Cache write, 5 minutes") == "cache_write_5m"
      # Five minutes or an hour moves money between price rows; not a guess.
      assert Invoice.suggest_usage_type("cache_creation_input_tokens") == nil
      assert Invoice.suggest_usage_type("Prompt caching write") == nil
    end

    test "web search is a meter of its own now (ADR-0277)" do
      assert Invoice.suggest_usage_type("Web search") == "web_search"
    end

    test "leave anything else for the reader" do
      assert Invoice.suggest_usage_type("Code interpreter session") == nil
      assert Invoice.suggest_usage_type("") == nil
    end
  end
end
