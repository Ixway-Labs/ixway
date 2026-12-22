defmodule Ixway.Gateway.Refusal do
  @moduledoc """
  What the gateway tells a client, and records, when it refuses a request by
  policy.

  A refusal is read by two people who are rarely in the same room: the
  engineer whose harness printed it mid-task, and the operator who set the
  limit. So every message names the key, the limit it hit and when that
  limit lifts, in words, and the recorded row carries the same facts as
  fields so a page can say them without parsing the sentence.

  Pure functions over values the plug already holds. Nothing here reads a
  table or the database; it runs only once a refusal has been decided.

  It is also where a recorded row is recognised as a refusal afterwards
  (`refused?/2`), because the fields that make it one are written here. The
  request pages present rows by that predicate and the hourly rollups count
  by it, so a page and a count cannot disagree about what was refused.

  The error `type` and HTTP status a refusal answers with are not decided
  here. Clients and SDKs match on those, so they stay where they were.
  """

  alias Ixway.Gateway.Budget
  alias Ixway.Gateway.CodexAccounts

  @micro 1_000_000

  # Every `dimension` a recorded refusal carries: `rate_error/3` writes the
  # first two, `budget_error/2` the third. A new policy refusal adds its
  # value here, or no page presents it and no count includes it.
  @dimensions ~w(rpm tpm budget)

  @doc "The `error.dimension` values a policy refusal is recorded with."
  @spec dimensions() :: [String.t()]
  def dimensions, do: @dimensions

  @doc ~S"""
  Whether a recorded request was refused by this gateway's own policy — a
  key's rate limit or budget — rather than failed.

  Both are stored with status `gateway_error`; the recorded error's
  `dimension` is the difference. This is the one definition of a refusal:
  `IxwayWeb.RequestOutcome` presents rows by it, and the rollups count by it
  (`Ixway.Observe.Rollups.refused_count/0` is the same test spelled in SQL).

      iex> Ixway.Gateway.Refusal.refused?("gateway_error", %{"dimension" => "rpm"})
      true
      iex> Ixway.Gateway.Refusal.refused?("gateway_error", %{"message" => "no backend"})
      false
      iex> Ixway.Gateway.Refusal.refused?("upstream_error", %{"dimension" => "budget"})
      false
  """
  @spec refused?(status :: String.t() | nil, error :: map() | nil) :: boolean()
  def refused?("gateway_error", %{"dimension" => dimension}) when dimension in @dimensions,
    do: true

  def refused?(_status, _error), do: false

  @doc """
  The message for a budget refusal.

  The two causes read differently because the client acts on them
  differently: a key that `:reached` its budget can do nothing until the
  reset, while a key refused because this request `:would_exceed` it may
  still pass a smaller request now.
  """
  @spec budget_message(Budget.refusal()) :: String.t()
  def budget_message(%{cause: :reached} = refusal) do
    "Key #{key_name(refusal.key)} has reached its #{money(refusal.limit_micro)} " <>
      "#{refusal.window} budget (resets #{instant(refusal.resets_at)}). " <>
      "Ask your ixway operator to raise the budget."
  end

  def budget_message(%{cause: :would_exceed} = refusal) do
    "Key #{key_name(refusal.key)} is at #{money(refusal.spent_micro)} of its " <>
      "#{money(refusal.limit_micro)} #{refusal.window} budget; this request's worst case " <>
      "(#{money(refusal.estimate_micro)}, priced at its full output-token cap) would exceed it. " <>
      "Send a smaller output-token cap, wait for the reset at #{instant(refusal.resets_at)}, " <>
      "or ask your ixway operator to raise the budget."
  end

  @doc "The reset instant as the `x-ixway-budget-reset` header carries it: ISO 8601, UTC."
  @spec reset_header(Budget.refusal()) :: String.t()
  def reset_header(%{resets_at: resets_at}), do: DateTime.to_iso8601(resets_at)

  @doc """
  Whole seconds until a budget window resets, at least 1: the `retry-after`
  a budget refusal carries, as every gateway-originated 429 does.
  """
  @spec budget_retry_after(DateTime.t(), now :: DateTime.t()) :: pos_integer()
  def budget_retry_after(%DateTime{} = resets_at, now \\ DateTime.utc_now()),
    do: max(1, DateTime.diff(resets_at, now))

  @doc """
  The `error` map a budget refusal is recorded with.

  `dimension` is the field the dashboard reads to present a row as refused
  by policy rather than failed; the rate refusal has always carried one.
  """
  @spec budget_error(Budget.refusal(), message :: String.t()) :: map()
  def budget_error(refusal, message) do
    %{
      "type" => "rate_limit_error",
      "dimension" => "budget",
      "cause" => Atom.to_string(refusal.cause),
      "key" => refusal.key.name,
      "window" => refusal.window,
      "budget_usd" => usd(refusal.limit_micro),
      "spent_usd" => usd(refusal.spent_micro),
      "estimate_usd" => usd(refusal.estimate_micro),
      "resets_at" => reset_header(refusal),
      "message" => message
    }
  end

  @doc """
  The message for a per-minute rate refusal.

  RPM counts admissions. TPM counts settled uncached input, cache writes and
  output. Both refuse once their count reaches the limit for the UTC minute.
  """
  @spec rate_message(key :: map(), dimension :: :rpm | :tpm, retry_after :: pos_integer()) ::
          String.t()
  def rate_message(key, :rpm, retry_after) do
    "Key #{key_name(key)} has used its #{rate_limit(key, :rpm)} for this UTC minute. " <>
      retry(retry_after)
  end

  def rate_message(key, :tpm, retry_after) do
    "Key #{key_name(key)} has used its #{rate_limit(key, :tpm)} for this UTC minute " <>
      "(uncached input, cache writes and output; cache reads excluded). " <>
      retry(retry_after)
  end

  defp retry(seconds), do: "Retry in #{seconds}s, when the next minute starts."

  @doc "The `error` map a rate refusal is recorded with."
  @spec rate_error(key :: map(), dimension :: :rpm | :tpm, message :: String.t()) :: map()
  def rate_error(key, dimension, message) do
    %{
      "type" => "rate_limit_error",
      "dimension" => Atom.to_string(dimension),
      "key" => key.name,
      "limit" => limit_value(key, dimension),
      "message" => message
    }
  end

  defp rate_limit(%{rpm_limit: 1}, :rpm), do: "limit of 1 request per minute"

  defp rate_limit(%{rpm_limit: limit}, :rpm) when is_integer(limit),
    do: "limit of #{delimit(limit)} requests per minute"

  defp rate_limit(%{tpm_limit: limit}, :tpm) when is_integer(limit),
    do: "limit of #{delimit(limit)} tokens per minute"

  defp rate_limit(_key, :rpm), do: "requests-per-minute limit"
  defp rate_limit(_key, :tpm), do: "tokens-per-minute limit"

  defp limit_value(key, :rpm), do: Map.get(key, :rpm_limit)
  defp limit_value(key, :tpm), do: Map.get(key, :tpm_limit)

  @doc """
  Why a pooled Codex account could not take a request, as a clause a client
  can read. The cause comes from `CodexAccounts.diagnose/4`.
  """
  @spec codex_cause(CodexAccounts.cause()) :: String.t()
  def codex_cause(:status_unknown),
    do: "the account's status has not been refreshed recently"

  def codex_cause({:state, "paused"}), do: "the account is paused"
  def codex_cause({:state, "revoked"}), do: "the account has been removed from the pool"
  def codex_cause({:state, "reauth_required"}), do: "the account needs to be signed in again"
  def codex_cause({:state, "pending"}), do: "the account is still being checked"
  def codex_cause({:state, _state}), do: "the account is not active"
  def codex_cause(:token_expiring), do: "the account's sign-in is expiring and being renewed"
  def codex_cause(:key_not_allowed), do: "this key is not allowed to use the account"
  def codex_cause(:model_not_allowed), do: "the account is not allowed to serve this model"

  def codex_cause(:quota_stale),
    do: "the account's quota has not been checked in the last two minutes"

  def codex_cause({:blocked, status}) when is_integer(status),
    do: "OpenAI refused the account's last request (HTTP #{status}); it waits for its next check"

  def codex_cause({:blocked, _status}),
    do: "OpenAI refused the account's last request; it waits for its next check"

  def codex_cause(:quota_denied), do: "OpenAI reports the account has no quota available"
  def codex_cause(:quota_unreported), do: "OpenAI has not reported the account's quota"

  def codex_cause({:window_reset, _at}),
    do: "a quota window has just reset and has not been re-read yet"

  def codex_cause({:quota_exhausted, used, reset_at, _credit_state}),
    do: "the account has used #{percent(used)} of a quota window#{resetting(reset_at)}"

  def codex_cause({:reserved, used, reset_at}),
    do:
      "the account is at #{percent(used)} of a quota window, and the rest is reserved for " <>
        "interactive requests#{resetting(reset_at)}"

  defp percent(used) when is_number(used), do: "#{round(used)}%"
  defp percent(_used), do: "all"

  defp resetting(reset_at) when is_integer(reset_at) do
    case DateTime.from_unix(reset_at) do
      {:ok, at} -> " (resets #{instant(at)})"
      {:error, _} -> ""
    end
  end

  defp resetting(_reset_at), do: ""

  @doc ~S"""
  Micro-USD as a reader expects money: two decimals, thousands grouped, and
  more precision only where two decimals would round a real amount to zero.

      iex> Ixway.Gateway.Refusal.money(500_000)
      "$0.50"
      iex> Ixway.Gateway.Refusal.money(1_250_000_000)
      "$1,250.00"
      iex> Ixway.Gateway.Refusal.money(1_000)
      "$0.001"
  """
  @spec money(micro :: non_neg_integer()) :: String.t()
  def money(micro) when is_integer(micro) and micro > 0 and micro < 10_000 do
    "$" <> (micro |> Decimal.new() |> Decimal.div(@micro) |> Decimal.normalize() |> plain())
  end

  def money(micro) when is_integer(micro) do
    dollars = div(micro, @micro)
    cents = micro |> rem(@micro) |> Kernel./(10_000) |> round()
    {dollars, cents} = if cents == 100, do: {dollars + 1, 0}, else: {dollars, cents}
    "$#{delimit(dollars)}.#{String.pad_leading(Integer.to_string(cents), 2, "0")}"
  end

  defp usd(micro),
    do: micro |> Decimal.new() |> Decimal.div(@micro) |> Decimal.round(6) |> plain()

  defp plain(decimal), do: Decimal.to_string(decimal, :normal)

  defp delimit(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.to_charlist()
    |> Enum.chunk_every(3)
    |> Enum.join(",")
    |> String.reverse()
  end

  @doc "A UTC instant to the minute, as a refusal message states it."
  @spec instant(DateTime.t()) :: String.t()
  def instant(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")

  defp key_name(%{name: name}) when is_binary(name) and name != "", do: ~s("#{name}")
  defp key_name(_key), do: "(unnamed)"
end
