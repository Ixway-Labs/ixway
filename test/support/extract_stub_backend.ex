defmodule Ixway.ExtractStubBackend do
  @moduledoc """
  The labeling backend for tests: canned responses, no HTTP, no model. The
  suite tests the labeling *contract* — digest in, normalized row out — never
  live label quality (ADR-0030: that is the held-out evaluation's job, not
  ExUnit's).

  Tests park the desired response in the calling process with
  `Process.put(:extract_stub_response, {:ok, ...} | {:error, ...})`; the
  Labeler calls the backend in the caller's process, so this stays
  async-safe. Without one parked, a well-formed default label is returned.

  Every `label_turn/1` bumps `:extract_stub_calls` in the caller's process —
  the memo-skip tests count backend calls, since "zero calls" *is* the
  contract they pin.
  """

  @behaviour Ixway.Observe.Extract.Backend

  @default_label %{
    "summary" => "fixed the flaky login test",
    "activity" => "fix",
    "domain" => "software",
    "keywords" => ["flaky-test", "login"],
    "work_products" => []
  }

  @impl true
  def id, do: "stub"

  @default_call_label %{"summary" => "listed the failing tests"}

  @impl true
  def label_turn(_digest) do
    Process.put(:extract_stub_calls, calls() + 1)

    Process.get(
      :extract_stub_response,
      {:ok, %{label: @default_label, model_id: "stub-model-v1"}}
    )
  end

  # Parked separately (`:extract_stub_call_response`) because the shapes
  # differ, but counted on the same counter — "zero backend calls" is the
  # memo contract for both tiers.
  @impl true
  def label_call(_digest) do
    Process.put(:extract_stub_calls, calls() + 1)

    Process.get(
      :extract_stub_call_response,
      {:ok, %{label: @default_call_label, model_id: "stub-model-v1"}}
    )
  end

  @default_session_label %{
    "purpose" => "fix the flaky login test and land it",
    "narrative" => "Reproduced the failure, traced it to the session plug, and fixed it.",
    "primary_activity" => "fix",
    "primary_domain" => "software",
    "archetype" => "focused_task",
    "outcome" => "delivered",
    "keywords" => ["flaky-test", "login"]
  }

  # Same counter again: "zero backend calls" is the memo contract at every
  # tier, so a test that asserts it must see all three kinds of call.
  @impl true
  def label_session(_digest) do
    Process.put(:extract_stub_calls, calls() + 1)

    Process.get(
      :extract_stub_session_response,
      {:ok, %{label: @default_session_label, model_id: "stub-model-v1"}}
    )
  end

  @doc "How many times this process has called the stub."
  @spec calls() :: non_neg_integer()
  def calls, do: Process.get(:extract_stub_calls, 0)
end
