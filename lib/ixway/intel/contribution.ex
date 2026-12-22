defmodule Ixway.Intel.Contribution do
  @moduledoc """
  Drives the sidecar seam, under two switches that are deliberately not one:
  `sidecar:` names the module (who), `contribute:` is the consent to send
  (whether). Consent is its own explicit opt-in per ADR-0031's posture — a
  fingerprint is a statement about a prompt, and naming a sidecar must not
  by itself start sending it anything.

  **Both directions need that consent, including asking for a score.**
  Consulting the registry means putting the fingerprint on the wire; whether
  the far side then keeps it is a promise only the far side can make, and
  the OSS core cannot enforce a promise it cannot see. Gating contribution
  while letting consultation egress the identical bytes would be a consent
  surface that describes intent rather than behaviour — so `efficacy/1`
  answers `:unknown` until the operator has said yes, and the knob's
  documentation says egress rather than "contribute".

  Offers are best-effort: a failed or raising sidecar is counted
  (`[:ixway, :intel, :contribution_failed]`) and logged, never retried and
  never allowed to fail the fingerprint that triggered it — the seam's
  reliability story belongs to the sidecar client, not the derive loop.
  """

  require Logger

  alias Ixway.Intel
  alias Ixway.Intel.TurnFingerprint
  alias Ixway.Operator.Settings

  @doc "The configured sidecar module, or `nil` — the default, and a full answer."
  @spec sidecar() :: module() | nil
  def sidecar, do: Keyword.get(Intel.config(), :sidecar)

  @doc """
  Whether the operator consented to fingerprints leaving for the sidecar —
  in either direction, since both put the same bytes on the wire.
  """
  @spec contribute?() :: boolean()
  def contribute? do
    case Settings.resolve("intel.contribute") do
      {:ok, %{source: source, value: value}} when source in [:environment, :store] -> value
      _default -> Keyword.get(Intel.config(), :contribute, false)
    end
  end

  @doc "Offers one freshly derived fingerprint, when configured and consented."
  @spec offer(row :: TurnFingerprint.t()) :: :ok
  def offer(%TurnFingerprint{} = row) do
    case sidecar() do
      nil ->
        :ok

      module when is_atom(module) ->
        if contribute?(), do: send_to(module, [payload(row)])
        :ok
    end
  end

  @doc """
  Asks the sidecar for an efficacy score. `:unknown` without a configured
  sidecar — and equally without egress consent, because the question ships
  the fingerprint.
  """
  @spec efficacy(row :: TurnFingerprint.t()) :: {:ok, float()} | :unknown
  def efficacy(%TurnFingerprint{} = row) do
    case sidecar() do
      nil -> :unknown
      module -> if contribute?(), do: module.efficacy(payload(row)), else: :unknown
    end
  end

  @doc """
  The seam payload for a fingerprint row — the whole of what may cross.
  Deliberately without the digest hash; `Ixway.Intel.Sidecar` says why, and
  what that does and does not protect.
  """
  @spec payload(row :: TurnFingerprint.t()) :: Ixway.Intel.Sidecar.payload()
  def payload(%TurnFingerprint{} = row) do
    %{
      fingerprint: row.fingerprint,
      bits: row.bits,
      epsilon: row.epsilon,
      dims: row.dims,
      model_id: row.model_id,
      model_revision: row.model_revision,
      pipeline_version: row.pipeline_version
    }
  end

  defp send_to(module, payloads) do
    case module.contribute(payloads) do
      :ok ->
        :telemetry.execute([:ixway, :intel, :contributed], %{count: length(payloads)}, %{})
        :ok

      {:error, reason} ->
        count_failure(module, reason)
    end
  rescue
    # A sidecar client is third-party code behind a seam; a raise there must
    # degrade to a counted failure, not take down the derive loop.
    exception -> count_failure(module, exception)
  end

  defp count_failure(module, reason) do
    :telemetry.execute([:ixway, :intel, :contribution_failed], %{count: 1}, %{})
    Logger.warning("intel contribution via #{inspect(module)} failed: #{inspect(reason)}")
    :ok
  end
end
