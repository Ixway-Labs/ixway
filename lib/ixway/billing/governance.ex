defmodule Ixway.Billing.Governance do
  @moduledoc """
  Scope-bound immutable proposals with independent approvals and audited activation.
  Financial commands resolve permission on every call. No request-supplied role,
  settings source label, or queued job can confer approval authority.
  """
  import Ecto.Query
  alias Ixway.Billing.{Authority, Document, Event, Terms}
  alias Ixway.Billing.Projector
  alias Ixway.Repo
  alias Ixway.Routing.Intelligence.Config
  @topic "ixway:billing:authority"

  @doc "Returns the PubSub topic for financial document changes."
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc "Lists documents for a financial scope after verifying the actor’s view permission."
  @spec list(String.t(), String.t()) :: {:ok, [Document.t()]} | {:error, atom()}
  def list(scope, actor) do
    with :ok <- Authority.authorize(actor, scope, "view"),
         {:ok, scope} <- Ecto.UUID.cast(scope) do
      {:ok,
       Repo.all(
         from d in Document,
           where: d.scope_id == ^scope,
           order_by: [desc: d.inserted_at],
           limit: 200
       )}
    else
      :error -> {:error, :invalid_scope}
      error -> error
    end
  end

  @doc "Looks up a document within the actor’s authorized financial scope."
  @spec get(String.t(), term(), String.t()) :: {:ok, Document.t()} | {:error, atom()}
  def get(scope, id, actor) do
    with :ok <- Authority.authorize(actor, scope, "view"),
         {:ok, scope} <- Ecto.UUID.cast(scope),
         {:ok, uuid} <- Ecto.UUID.cast(id),
         %Document{} = doc <- Repo.get_by(Document, id: uuid, scope_id: scope) do
      {:ok, doc}
    else
      {:error, :forbidden} = error -> error
      _ -> {:error, :not_found}
    end
  end

  @doc "Whether this installation holds any financial document, in any scope or state."
  @spec any?() :: boolean()
  def any?, do: Repo.exists?(Document)

  @doc "Validates the proposed terms and records an immutable revision with its audit event."
  @spec propose(String.t(), String.t(), map(), String.t()) ::
          {:ok, Document.t()} | {:error, term()}
  def propose(scope, kind, body, actor) when is_map(body) do
    with :ok <- Authority.authorize(actor, scope, "propose"),
         {:ok, scope} <- Ecto.UUID.cast(scope),
         true <- byte_size(Jason.encode!(body)) <= 1_048_576,
         {:ok, subject, normalized} <- Terms.normalize(scope, kind, body, actor),
         true <- byte_size(Jason.encode!(normalized)) <= 1_048_576 do
      %Document{
        scope_id: scope,
        kind: kind,
        subject: subject,
        body: normalized,
        proposed_by: actor,
        revision: Config.fingerprint({scope, kind, normalized})
      }
      |> Ecto.Changeset.change()
      |> Ecto.Changeset.foreign_key_constraint(:scope_id)
      |> Repo.insert()
    else
      false -> {:error, :document_too_large}
      :error -> {:error, :invalid_scope}
      error -> error
    end
  end

  def propose(_, _, _, _), do: {:error, :invalid_document}

  @doc "Applies an authorized action to the expected document revision."
  @spec transition(String.t(), String.t(), String.t(), String.t(), String.t()) ::
          {:ok, Document.t()} | {:error, term()}
  def transition(scope, id, action, revision, actor) do
    with :ok <- Authority.authorize(actor, scope, action),
         {:ok, scope} <- Ecto.UUID.cast(scope),
         {:ok, id} <- Ecto.UUID.cast(id) do
      Repo.transaction(fn -> transition_locked(scope, id, action, revision, actor) end)
      |> publish()
    else
      :error -> {:error, :not_found}
      error -> error
    end
  end

  defp transition_locked(scope, id, action, revision, actor) do
    # Scope lock serializes activations, replacements and statement closure.
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 132))", [scope])

    doc =
      Repo.one(
        from d in Document, where: d.id == ^id and d.scope_id == ^scope, lock: "FOR UPDATE"
      )

    cond do
      is_nil(doc) -> Repo.rollback(:not_found)
      doc.revision != revision -> Repo.rollback(:stale_revision)
      takes_effect?(doc, action) -> Repo.rollback(:retired_document_kind)
      true -> apply_transition(doc, action, actor)
    end
  end

  # Savings agreements, statements and adjustments are retired kinds
  # (ADR-0303): one an earlier release recorded can still be read, verified
  # and retired, but never approved or activated, since either would put a
  # new financial document into effect.
  defp takes_effect?(doc, action),
    do:
      doc.kind in Terms.retired_kinds() and
        action in ~w(customer_approve platform_approve activate)

  defp apply_transition(%{state: "proposed"} = doc, action, actor)
       when action in ~w(customer_approve platform_approve) do
    prior = events(doc.id)
    if Enum.any?(prior, &(&1.action == action)), do: Repo.rollback(:already_approved)

    if Authority.hosted?() and Enum.any?(prior, &(&1.actor == actor)),
      do: Repo.rollback(:independent_approval_required)

    append(doc, action, actor)
    if length(prior) == 1, do: set_state(doc, "approved"), else: doc
  end

  defp apply_transition(%{state: "approved"} = doc, "activate", actor) do
    if not approved?(doc), do: Repo.rollback(:approval_authority_changed)

    prior =
      Repo.all(
        from d in Document,
          where:
            d.scope_id == ^doc.scope_id and d.kind == ^doc.kind and d.subject == ^doc.subject and
              d.state == "active"
      )

    Enum.each(prior, fn d ->
      append(d, "retire", actor)
      set_state(d, "retired")
    end)

    append(doc, "activate", actor)
    set_state(doc, "active")
  end

  # An active statement or adjustment is final; anything not yet in effect,
  # and an active route price or agreement, can be retired.
  defp apply_transition(%{state: state, kind: kind} = doc, "retire", actor)
       when state in ~w(proposed approved) or
              (state == "active" and kind in ~w(tariff agreement)) do
    append(doc, "retire", actor)
    set_state(doc, "retired")
  end

  defp apply_transition(_, _, _), do: Repo.rollback(:invalid_transition)

  defp append(doc, action, actor),
    do:
      Repo.insert!(%Event{
        document_id: doc.id,
        revision: doc.revision,
        action: action,
        actor: actor,
        authority_mode: if(Authority.hosted?(), do: "hosted", else: "self_hosted")
      })

  defp set_state(doc, state), do: Repo.update!(Ecto.Changeset.change(doc, state: state))

  @doc "Reads the document’s audit events in chronological order."
  @spec events(String.t()) :: [Event.t()]
  def events(id),
    do: Repo.all(from e in Event, where: e.document_id == ^id, order_by: e.inserted_at)

  @doc "Checks historical approval evidence against the deployment's current independence rule."
  @spec approved?(Document.t()) :: boolean()
  def approved?(doc), do: approvals_valid?(doc, events(doc.id))

  @doc "Checks both approvals for this revision, including actor independence in hosted mode."
  @spec approvals_valid?(Document.t(), [Event.t()]) :: boolean()
  def approvals_valid?(doc, events) do
    approvals =
      Enum.filter(
        events,
        &(&1.revision == doc.revision and &1.action in ~w(customer_approve platform_approve))
      )

    MapSet.equal?(
      MapSet.new(approvals, & &1.action),
      MapSet.new(~w(customer_approve platform_approve))
    ) and
      (not Authority.hosted?() or hosted_approvals?(approvals))
  end

  defp hosted_approvals?(approvals) do
    MapSet.size(MapSet.new(approvals, & &1.actor)) == 2 and
      Enum.all?(approvals, &(&1.authority_mode == "hosted"))
  end

  @doc "Selects the document identity, revision and terms preserved for subsequent calculations."
  @spec snapshot(Document.t()) :: map()
  def snapshot(doc),
    do: %{
      "id" => doc.id,
      "scope_id" => doc.scope_id,
      "revision" => doc.revision,
      "subject" => doc.subject,
      "kind" => doc.kind,
      "body" => doc.body
    }

  defp publish({:ok, _} = result) do
    Ixway.Commands.after_commit(fn ->
      Projector.refresh_safe()
      Phoenix.PubSub.broadcast(Ixway.PubSub, @topic, :billing_changed)
    end)

    result
  end

  defp publish(error), do: error
end
