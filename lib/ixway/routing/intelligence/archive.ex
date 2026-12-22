defmodule Ixway.Routing.Intelligence.Archive do
  @moduledoc "Archive closed campaign evidence out of serving and recent lists while retaining audit and label links."
  import Ecto.Query
  alias Ixway.Gateway.Routing.SystemOne.Cache
  alias Ixway.Repo
  alias Ixway.Routing.Intelligence.{Campaign, CampaignEvent, Judgment}
  @topic "ixway:system_one:archives"

  @doc "Archives a stopped campaign’s evidence while retaining its label and audit references."
  @spec campaign(String.t(), binary() | nil) :: tuple()
  def campaign(id, actor) do
    result =
      Repo.transaction(fn ->
        row = Repo.one!(from c in Campaign, where: c.id == ^id, lock: "FOR UPDATE")
        if row.phase != "stopped", do: Repo.rollback(:stop_campaign_first)

        if Repo.exists?(
             from j in Judgment, where: j.campaign_id == ^id and j.verdict == "pending"
           ),
           do: Repo.rollback(:unresolved_claims)

        now = DateTime.utc_now()

        {count, _} =
          Repo.update_all(
            from(j in Judgment, where: j.campaign_id == ^id and is_nil(j.archived_at)),
            set: [archived_at: now, updated_at: now]
          )

        if count > 0,
          do:
            Repo.insert!(%CampaignEvent{
              campaign_id: id,
              actor_id: actor,
              action: "archived",
              evidence: %{"judgments" => count, "retention" => "audit_rows_retained"},
              inserted_at: now
            })

        count
      end)

    if match?({:ok, _}, result) do
      Cache.remove_campaign(id)
      Phoenix.PubSub.broadcast(Ixway.PubSub, @topic, {:archived, id})
    end

    result
  end

  @doc "Archives a bounded batch of judgments from campaigns stopped more than thirty days ago."
  @spec expired() :: :ok
  def expired do
    cutoff = DateTime.add(DateTime.utc_now(), -30 * 86_400, :second)

    ids =
      Repo.all(
        from c in Campaign,
          join: j in Judgment,
          on: j.campaign_id == c.id,
          where: c.phase == "stopped" and c.phase_started_at < ^cutoff and is_nil(j.archived_at),
          distinct: c.id,
          select: c.id,
          limit: 32
      )

    Enum.each(ids, &campaign(&1, nil))
    :ok
  end
end
