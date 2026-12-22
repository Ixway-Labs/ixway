defmodule Ixway.Intel.ContributionTest do
  @moduledoc """
  The sidecar seam, exercised by the stub consumer. Two switches on
  purpose — a configured sidecar without the contribute consent sends
  nothing — and the payload is pinned: what crosses the seam is the noised
  fingerprint plus generation identity, never a content hash.
  """

  use ExUnit.Case, async: false

  alias Ixway.Intel.{Contribution, TurnFingerprint}
  alias Ixway.IntelStubSidecar

  @row %TurnFingerprint{
    digest_hash: :crypto.hash(:sha256, "content"),
    model_id: "intel-stub",
    model_revision: "stub-rev-1",
    pipeline_version:
      "ixway.fingerprint.v1(bits=64,eps=2.0,seed=42,redact=ixway.intel-redact.v1)",
    dims: 16,
    embedding: <<0::size(16 * 32)>>,
    bits: 64,
    epsilon: 2.0,
    fingerprint: <<1, 2, 3, 4, 5, 6, 7, 8>>
  }

  setup do
    original = Application.get_env(:ixway, Ixway.Intel)

    on_exit(fn ->
      if original,
        do: Application.put_env(:ixway, Ixway.Intel, original),
        else: Application.delete_env(:ixway, Ixway.Intel)
    end)

    IntelStubSidecar.reset()
    :ok
  end

  test "no sidecar configured — the default — is a complete answer" do
    Application.delete_env(:ixway, Ixway.Intel)

    assert Contribution.offer(@row) == :ok
    assert Contribution.efficacy(@row) == :unknown
    assert IntelStubSidecar.seen() == []
  end

  test "a sidecar without egress consent receives nothing, in either direction" do
    Application.put_env(:ixway, Ixway.Intel, sidecar: IntelStubSidecar)

    assert Contribution.offer(@row) == :ok
    assert IntelStubSidecar.seen() == []

    # Consultation is not the exception it looks like: asking the registry
    # for a score puts the same fingerprint on the wire as contributing one,
    # and whether the far side keeps it is a promise this repo cannot see
    # kept. So one consent covers both, and without it the answer is
    # `:unknown` rather than a quiet egress.
    assert Contribution.efficacy(@row) == :unknown
  end

  test "with consent, consultation is answered" do
    Application.put_env(:ixway, Ixway.Intel, sidecar: IntelStubSidecar, contribute: true)

    assert Contribution.efficacy(@row) == {:ok, 0.5}
  end

  test "with consent, the payload crosses — and only the payload" do
    Application.put_env(:ixway, Ixway.Intel, sidecar: IntelStubSidecar, contribute: true)

    assert Contribution.offer(@row) == :ok
    assert [payload] = IntelStubSidecar.seen()

    assert payload == %{
             fingerprint: <<1, 2, 3, 4, 5, 6, 7, 8>>,
             bits: 64,
             epsilon: 2.0,
             dims: 16,
             model_id: "intel-stub",
             model_revision: "stub-rev-1",
             pipeline_version:
               "ixway.fingerprint.v1(bits=64,eps=2.0,seed=42,redact=ixway.intel-redact.v1)"
           }

    # The digest hash is deliberately absent: a content hash beside the
    # fingerprint would be an exact-match membership oracle.
    refute Map.has_key?(payload, :digest_hash)
  end

  test "a failing or raising sidecar is counted, never raised" do
    Application.put_env(:ixway, Ixway.Intel, sidecar: IntelStubSidecar, contribute: true)

    handler = "contribution-test-#{inspect(self())}"

    :telemetry.attach(
      handler,
      [:ixway, :intel, :contribution_failed],
      fn _event, measurements, _metadata, pid -> send(pid, {:failed, measurements}) end,
      self()
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    Process.put(:intel_stub_sidecar_result, {:error, :registry_down})
    assert Contribution.offer(@row) == :ok
    assert_receive {:failed, %{count: 1}}

    Process.put(:intel_stub_sidecar_result, :raise)
    assert Contribution.offer(@row) == :ok
    assert_receive {:failed, %{count: 1}}
  end
end
