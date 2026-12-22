defmodule Plumbline.Api.Ixway.Gateway.BudgetTest do
  use Plumbline.APICase, async: true

  public_api Ixway.Gateway.Budget do
    @type refusal() :: %{
            key: Ixway.Gateway.Key.t(),
            cause: :reached | :would_exceed,
            window: String.t(),
            limit_micro: non_neg_integer(),
            spent_micro: non_neg_integer(),
            estimate_micro: non_neg_integer(),
            resets_at: DateTime.t()
          }
    @function check: 1
    @spec check(Ixway.Gateway.Key.t(), estimate_micro :: non_neg_integer()) ::
            :ok | {:error, :budget_exhausted}
    @function enforce: 1
    @spec enforce(Ixway.Gateway.Key.t(), estimate_micro :: non_neg_integer()) ::
            :ok | {:error, {:budget_exhausted, refusal()}}
    @spec estimate_decision_micro(map(), binary(), pos_integer() | nil) :: non_neg_integer()
    @spec estimate_input_tokens(binary()) :: non_neg_integer()
    @spec estimate_micro(
            model :: String.t(),
            raw_body :: binary(),
            max_tokens :: pos_integer() | nil
          ) ::
            non_neg_integer()
    @spec record_spend(key_id :: binary(), window :: term(), micro_usd :: non_neg_integer()) ::
            :ok
    @spec recorded_micro(Ixway.Gateway.Key.t(), window :: term(), now :: DateTime.t()) ::
            non_neg_integer()
    @spec spent_micro(key_id :: binary(), window :: term()) :: non_neg_integer()
    @spec table() :: atom()
    @spec to_micro(Decimal.t() | nil) :: non_neg_integer()
    @spec warm() :: :ok
    @spec warm(keys :: [Ixway.Gateway.Key.t()]) :: :ok
    @spec window_end(window :: String.t(), now :: DateTime.t()) :: DateTime.t()
    @spec window_key(window :: String.t(), now :: DateTime.t()) :: term()
    @spec window_key_string(window_key :: term()) :: String.t()
    @spec window_start(window :: String.t(), now :: DateTime.t()) :: DateTime.t()
  end
end
