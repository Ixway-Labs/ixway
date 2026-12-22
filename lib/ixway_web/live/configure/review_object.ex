defmodule IxwayWeb.Configure.ReviewObject do
  @moduledoc """
  A change to something stored outside the settings catalogue, staged in a
  Configure page's draft beside its setting changes (ADR-0248 decision 2): a
  price row, a route tariff, one field of a document.

  An editor builds the change itself and stages it with
  `IxwayWeb.Configure.Review.stage_object/2`. From there it behaves like a
  staged setting: the review bar counts it, the review dialog lists it with
  Unstage, and Save commits it with the rest of the page's draft, as one.

  The module that stages a change answers for it twice:

  * `c:review_entry/1` says how the review dialog shows it: its label, its
    scope badge, before → after in the editor's own terms, and any
    consequence lines.
  * `c:commit/2` writes it. Review calls it inside the review's one checked
    transaction, after the frame has admitted the `save_draft` event. That
    admission is the review bar's, not this editor's, so `commit/2` **must
    re-check the viewer's authority for this change, and the revision the
    change was staged against**, and refuse with `{:error, reason}` when
    either fails. A forged event can stage anything; only `commit/2` stops it
    being written.

  A refusal is reported as a setting's is: the dialog opens on it, names the
  change (`Not saved:` and `IxwayWeb.Configure.Save.describe_failure/1` of the
  reason, or the reason itself when it is a sentence), the review's
  transaction rolls back so nothing in the draft is saved, and the draft is
  kept as it was. Review runs each `commit/2` in a nested transaction and rolls
  it back on `{:error, reason}`, which marks the whole review for rollback, so
  a `commit/2` need not open one; it must not query again after a refusal of
  its own.

  A change carried through sign-in (ADR-0251 decision 4) is restored only
  when its module still declares this behaviour.
  """

  @typedoc """
  One staged change. `key` is unique within the page's draft and should be
  namespaced by the editor (`"pricing:override:new"`), so it can never collide
  with a setting key. `payload` is the editor's own; keep it small and plain,
  because a draft carried through sign-in rides in a cookie.
  """
  @type change :: %{
          required(:key) => String.t(),
          required(:object) => module(),
          required(:payload) => term(),
          required(:revision) => term(),
          required(:order) => integer()
        }

  @type entry :: %{
          required(:label) => String.t(),
          required(:scope) => String.t(),
          required(:before) => String.t(),
          required(:after) => String.t(),
          optional(:consequences) => [String.t()]
        }

  @doc "How the review dialog shows the change."
  @callback review_entry(change()) :: entry()

  @doc """
  Writes the change, re-checking the viewer's authority and the revision it
  was staged against. Runs inside the review's transaction.
  """
  @callback commit(scope :: term(), change()) :: {:ok, term()} | {:error, term()}

  @doc """
  Retires an editor's unchanged, never-started proposal when explicitly
  discarded or unstaged. Must be idempotent and recheck authority. It must
  never undo a committed operation or release dispatched work.
  """
  @callback discard(scope :: term(), change()) :: :ok | {:error, term()}
  @optional_callbacks discard: 2
end
