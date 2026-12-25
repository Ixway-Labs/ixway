defmodule Ixway.Efficiency.Own do
  @moduledoc """
  Counts of the reader's own open findings, for `/me` and the notification bell.

  Only findings on personal keys the signed-in person holds are counted, even
  for an owner who may read everybody's. `Ixway.Efficiency.Scope` decides
  whether they are visible at all, on every call, so a count disappears with the
  access behind it. A finding counts as open until it or its recommendation has
  been reviewed.
  """
  import Ecto.Query
  alias Ixway.Accounts.Scope, as: AccountScope
  alias Ixway.Efficiency.{Finding, Issue, IssueImpact, Scope}
  alias Ixway.Repo

  @retained_days 30
  @new_days 7

  @doc "How many days a finding counts as new after Ixway first saw it."
  @spec new_days() :: pos_integer()
  def new_days, do: @new_days

  @doc "Open findings last seen inside the period."
  @spec open(caller :: AccountScope.t() | nil, bounds :: {DateTime.t(), DateTime.t()}) ::
          non_neg_integer()
  def open(caller, {_from, _to} = bounds),
    do: count(caller, &IssueImpact.within(&1, :last_seen_at, bounds))

  @doc "Open findings Ixway first saw in the last seven days."
  @spec new(caller :: AccountScope.t() | nil) :: non_neg_integer()
  def new(caller) do
    since = DateTime.add(DateTime.utc_now(), -@new_days, :day)
    count(caller, &where(&1, [f], f.first_seen_at >= ^since))
  end

  defp count(%AccountScope{actor_type: :human, actor_id: owner} = caller, narrow)
       when is_binary(owner) do
    scope = Scope.for_caller(caller)
    cutoff = DateTime.add(DateTime.utc_now(), -@retained_days, :day)

    from(f in Finding,
      join: k in subquery(Scope.visible_keys(scope, scope.projects)),
      on: k.id == f.virtual_key_id and k.project_id == f.project_id,
      left_join: i in Issue,
      on: i.id == f.issue_id,
      where: k.custody_kind == "personal" and k.owner_user_id == type(^owner, :binary_id),
      where: f.last_seen_at >= ^cutoff and f.review_state == "open",
      where: is_nil(i.review_state) or i.review_state == "open"
    )
    |> narrow.()
    |> Repo.aggregate(:count)
  end

  defp count(_caller, _narrow), do: 0
end
