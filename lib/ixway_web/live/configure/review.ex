defmodule IxwayWeb.Configure.Review do
  @moduledoc """
  The one save convention for Configure's generic settings (ADR-0248
  decision 2): editing stages a draft, a review bar at the bottom of the page
  counts it, and Save commits it.

  ## The draft is per page

  A draft belongs to one page, `{area, tab}`.
  Moving to another tab or area keeps it: the drafts live in the LiveView
  process keyed by page, the tab list marks a page holding one, and coming
  back shows it again. Leaving Configure altogether asks first
  (`assets/js/review_guard.js`), because the process goes with the page.
  Discard empties only the open page's draft. An object may retire its unchanged,
  never-started proposal through the optional `ReviewObject.discard/2` callback.
  Discard never cancels an already started operation.

  ## Save is atomic

  Every Configure event already runs inside one checked transaction
  (`IxwayWeb.AccessPolicy.event/5`, `Ixway.Commands.run/5`), and a refused
  nested write marks that whole transaction for rollback. So a review commits
  as one: each change still goes through `Ixway.Operator.Settings.put_checked/5`
  or `reset_checked/4` (authority, assurance, environment, managed and
  revision checks), the first refusal names its field, and nothing is saved
  until it is fixed or unstaged. The draft stays as it was. A review's checked
  audit receipts and each setting's `SettingChange` row share a correlation id.

  ## Returning to a draft (ADR-0251 decision 4)

  Save with a lapsed sign-in opens the review dialog on its verification
  step. The step posts the existing sign-in form (`/users/log-in`, or the
  identity provider's step-up) with a return address that carries the draft,
  encrypted and bound to the account (`return_path/1`). Back on the page,
  `restore/2` puts the draft back and saves it through the same checked path
  as the Save button. Revision fencing makes a replayed address harmless: its
  revisions are stale once it has saved.

  A browser session ending carries supported controls from the open page.
  Its separately marked payload restores staged changes for explicit review.

  ## Editors of their own stage here too

  A typed editor over a setting stages the value it built with
  `stage_value/4`, which checks the value as a row would. A change to
  something stored outside the settings catalogue (a price row, a tariff, one
  field of a document) is an *object change*: the editor stages it with
  `stage_object/2`, and the module it names implements
  `IxwayWeb.Configure.ReviewObject`, which says how the dialog shows it and
  writes it at Save. That `commit/2` re-checks authority and revision itself,
  because the review bar's Save is admitted for every viewer who may open the
  page. A refused object change is reported like a refused setting: the dialog
  names it, nothing is saved, and the draft stays.
  """

  use IxwayWeb, :html

  import Phoenix.LiveView,
    only: [put_flash: 3, connected?: 1, push_patch: 2]

  alias Ixway.{Access, ManagedPolicy}
  alias Ixway.Accounts.Assurance
  alias Ixway.Intel.Models, as: IntelModels
  alias Ixway.Operator.{SettingPresentation, Settings}
  alias IxwayWeb.Configure.{Save, SettingRow}
  alias IxwayWeb.Controls

  # The settings an editor of their own stages through this draft rather
  # than a generic row (Gateway › Optimization's compression panel).
  @panel_keys ~w(shaping.enabled shaping.retrieval shaping.families)

  # Object changes sort after the settings the page draws.
  @object_order 1_000_000

  @salt "configure review draft"
  # Long enough to sign in and verify, short enough that an address in
  # history is useless by tomorrow.
  @max_age 1800
  # The address rides the session cookie through sign-in, so a draft too big
  # for it is refused here rather than overflowing the cookie.
  @max_token 2400
  # Leaves room for the enclosing account-bound login return in the cookie.
  @max_timeout_token 1600
  @timeout_controls ~w(toggle segmented select number money duration bytes)a

  @doc "The events this module answers."
  @spec events() :: [String.t()]
  def events,
    do:
      ~w(stage_setting stage_reset unstage_setting discard_draft open_review close_review save_draft verify_review)

  @doc """
  Starts a page with no drafts and the review closed. `reload` reads the
  page's rows again after a save or a Restore; it defaults to
  `IxwayWeb.SettingsLive.load/1`, and a LiveView of its own that hosts rows
  (`IxwayWeb.AccessLive`'s Sign-in tab) names its own. The page must also
  assign `:area` and `:tab`, which name the draft's page.
  """
  @spec init(
          socket :: Phoenix.LiveView.Socket.t(),
          opts :: [reload: (Phoenix.LiveView.Socket.t() -> Phoenix.LiveView.Socket.t())]
        ) ::
          Phoenix.LiveView.Socket.t()
  def init(socket, opts \\ []) do
    assign(socket,
      review_reload: Keyword.get(opts, :reload, &IxwayWeb.SettingsLive.load/1),
      drafts: %{},
      stage_errors: %{},
      review: nil,
      review_refusal: nil,
      review_return: nil,
      review_trigger: false
    )
  end

  @doc "Closes the dialog when the page changes; every page keeps its draft."
  @spec close(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def close(socket),
    do: assign(socket, review: nil, review_refusal: nil, review_trigger: false, stage_errors: %{})

  @doc "The open page's draft: staged changes keyed by setting key."
  @spec draft(assigns :: map()) :: %{String.t() => map()}
  def draft(%{drafts: drafts, area: area, tab: tab}), do: draft(drafts, area, tab)
  def draft(_assigns), do: %{}

  @doc "The changes staged for one area and tab."
  @spec draft(drafts :: map(), area :: String.t(), tab :: String.t() | nil) :: map()
  def draft(drafts, area, tab),
    do: drafts |> Map.get({area, tab}, %{}) |> Map.filter(&visible_change?/1)

  # Object keys are synthetic and their editors govern what they can stage
  # and show. Catalogue settings follow the current host presentation.
  defp visible_change?({_key, %{object: _}}), do: true
  defp visible_change?({key, _change}), do: ManagedPolicy.visible?(key)

  @doc "How many changes a page other than the open one holds staged."
  @spec staged_count(drafts :: map(), area :: String.t(), tab :: String.t() | nil) ::
          non_neg_integer()
  def staged_count(drafts, area, tab), do: map_size(Map.get(drafts, {area, tab}, %{}))

  @doc "A staged value, or `default` when `key` is not staged."
  @spec staged(draft :: map(), key :: String.t(), default :: term()) :: term()
  def staged(draft, key, default) do
    case draft do
      %{^key => %{value: :reset}} -> default
      %{^key => %{value: value}} -> value
      _ -> default
    end
  end

  @doc "Answers one of `events/0`, after the frame has authorized it."
  @spec handle_event(event :: String.t(), params :: map(), socket :: Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_event(
        "stage_setting",
        %{"setting" => %{"key" => "routing.batches_enabled", "value" => "automatic"} = params},
        socket
      ),
      do: handle_event("stage_reset", params, socket)

  def handle_event("stage_setting", %{"setting" => %{"key" => key} = params}, socket) do
    with {:ok, setting} <- page_setting(socket, key),
         {:ok, raw} <- submitted(setting, params),
         {:ok, value} <- cast(key, raw) do
      {:noreply,
       socket
       |> clear_error(key)
       |> stage(setting, value, params["revision"])
       |> stage_companion(key, value)}
    else
      # A picker searched, or a field with nothing in it yet: nothing to stage.
      :skip ->
        {:noreply, socket}

      {:error, :not_on_page} ->
        {:noreply, put_flash(socket, :error, "That setting is not on this page.")}

      {:error, sentence} ->
        {:noreply,
         socket
         |> unstage_key(key)
         |> assign(:stage_errors, Map.put(socket.assigns.stage_errors, key, sentence))}
    end
  end

  def handle_event("stage_reset", %{"key" => key} = params, socket) do
    case page_setting(socket, key) do
      {:ok, setting} -> {:noreply, stage(socket, setting, :reset, params["revision"])}
      {:error, _} -> {:noreply, put_flash(socket, :error, "That setting is not on this page.")}
    end
  end

  def handle_event("unstage_setting", %{"key" => key}, socket) do
    case discard_objects(socket, Map.take(draft(socket.assigns), [key])) do
      :ok -> {:noreply, unstage(socket, key)}
      {:error, reason} -> {:noreply, discard_refused(socket, reason)}
    end
  end

  def handle_event("discard_draft", _params, socket) do
    case discard_objects(socket, draft(socket.assigns)) do
      :ok ->
        {:noreply,
         socket
         |> assign(:drafts, Map.delete(socket.assigns.drafts, page(socket)))
         |> close()
         |> put_flash(:info, "Changes discarded. Nothing was saved.")
         # Editors that show their draft (a routing profile) read the stored
         # value again, as after a save.
         |> reload()}

      {:error, reason} ->
        {:noreply, discard_refused(socket, reason)}
    end
  end

  def handle_event("open_review", _params, socket) do
    {:noreply,
     if(draft(socket.assigns) == %{},
       do: socket,
       else: assign(socket, review: :review, review_refusal: nil)
     )}
  end

  def handle_event("close_review", _params, socket),
    do: {:noreply, assign(socket, review: nil, review_trigger: false)}

  def handle_event("save_draft", _params, socket), do: {:noreply, save(socket)}

  # The verification form posts to the sign-in controller itself; the server
  # only arms it (`phx-trigger-action`) and never holds the password.
  def handle_event("verify_review", _params, socket) do
    {:noreply, assign(socket, :review_trigger, socket.assigns.review == :verify)}
  end

  @doc """
  Stages a setting value an editor of its own built, such as a typed form over
  a document setting. The value is checked as a row's is; staging the value
  in force unstages the key.
  """
  @spec stage_value(
          socket :: Phoenix.LiveView.Socket.t(),
          key :: String.t(),
          value :: term(),
          revision :: term()
        ) :: {:ok, Phoenix.LiveView.Socket.t()} | {:error, String.t()}
  def stage_value(socket, key, value, revision) do
    with {:ok, setting} <- page_setting(socket, key),
         {:ok, value} <- cast(key, value) do
      {:ok, socket |> clear_error(key) |> stage(setting, value, revision)}
    else
      {:error, :not_on_page} -> {:error, "That setting is not on this page."}
      {:error, sentence} -> {:error, sentence}
    end
  end

  @doc """
  Stages an object change (`IxwayWeb.Configure.ReviewObject`) on the open
  page, replacing one staged under the same key.
  """
  @spec stage_object(
          socket :: Phoenix.LiveView.Socket.t(),
          change :: %{
            required(:key) => String.t(),
            required(:object) => module(),
            required(:payload) => term(),
            optional(:revision) => term(),
            optional(:order) => integer()
          }
        ) :: Phoenix.LiveView.Socket.t()
  def stage_object(socket, %{key: key, object: module, payload: payload} = change)
      when is_binary(key) and is_atom(module) do
    entry = %{
      key: key,
      object: module,
      payload: payload,
      revision: Map.get(change, :revision),
      order: Map.get(change, :order, @object_order)
    }

    socket |> put_change(key, entry) |> refresh_review()
  end

  @doc "Unstages one change, setting or object, from the open page's draft."
  @spec unstage(socket :: Phoenix.LiveView.Socket.t(), key :: String.t()) ::
          Phoenix.LiveView.Socket.t()
  def unstage(socket, key) do
    socket = socket |> unstage_key(key) |> clear_error(key)
    if draft(socket.assigns) == %{}, do: close(socket), else: refresh_review(socket)
  end

  defp discard_objects(socket, changes) do
    objects =
      Enum.filter(Map.values(changes), fn
        %{object: module} ->
          Code.ensure_loaded?(module) and function_exported?(module, :discard, 2)

        _ ->
          false
      end)

    discard_staged_objects(objects, socket.assigns.current_scope)
  end

  defp discard_staged_objects([], _scope), do: :ok

  defp discard_staged_objects(objects, scope) do
    case Ixway.Repo.transaction(fn -> Enum.each(objects, &discard_object!(&1, scope)) end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp discard_object!(%{object: module} = change, scope) do
    case module.discard(scope, change) do
      :ok -> :ok
      {:error, reason} -> Ixway.Repo.rollback(reason)
    end
  end

  defp discard_refused(socket, reason),
    do: put_flash(socket, :error, "Draft kept: #{Save.describe_failure(reason)}.")

  @doc """
  Commits the open page's draft through the checked path, or asks for
  verification in place when the sign-in has lapsed. Callers run it inside
  `IxwayWeb.AccessPolicy.event/5`, so the whole review is one transaction.
  """
  @spec save(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def save(socket) do
    draft = draft(socket.assigns)
    scope = socket.assigns.current_scope

    cond do
      draft == %{} ->
        socket

      not assured?(scope) ->
        verify(socket)

      true ->
        commit(socket, draft, scope)
    end
  end

  defp commit(socket, draft, scope) do
    changes = ordered(draft)

    result =
      Ixway.PlatformAnalytics.measure(scope, "configuration_save", fn ->
        apply_changes(scope, changes)
      end)

    case result do
      :ok ->
        socket
        |> assign(:drafts, Map.delete(socket.assigns.drafts, page(socket)))
        |> close()
        |> put_flash(:info, saved_message(changes))
        |> reload()

      # The refused write marked the review's transaction for rollback, so
      # nothing here may query again: the earlier writes are undone with it.
      {:error, key, reason} ->
        assign(socket,
          review: :review,
          review_refusal: {key, Save.describe_failure(reason)},
          review_trigger: false
        )
    end
  end

  defp apply_changes(scope, changes) do
    Enum.reduce_while(changes, :ok, fn change, :ok ->
      case write(scope, change) do
        {:ok, _setting} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, change.key, reason}}
      end
    end)
  end

  # In its own nested transaction, so a refusal rolls the whole review back
  # whether or not the object's own write path opened one.
  defp write(scope, %{object: module} = change) do
    Ixway.Repo.transaction(fn ->
      case module.commit(scope, change) do
        {:ok, result} -> result
        {:error, reason} -> Ixway.Repo.rollback(reason)
      end
    end)
  end

  defp write(scope, %{key: key, value: :reset, revision: revision}),
    do: Settings.reset_checked(scope, key, revision, "settings_live")

  defp write(scope, %{key: key, value: value, revision: revision}),
    do: Settings.put_checked(scope, key, value, revision, "settings_live")

  @doc "Reads the page's rows again, as `init/2`'s `reload` says."
  @spec reload(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def reload(socket), do: socket.assigns.review_reload.(socket)

  defp saved_message(changes) do
    count = length(changes)
    noun = if count == 1, do: "1 change", else: "#{count} changes"

    restart? =
      Enum.any?(changes, fn %{key: key} ->
        match?(%{apply: :restart}, Enum.find(Settings.definitions(), &(&1.key == key)))
      end)

    if restart?,
      do: "#{noun} saved. Some apply after the next restart.",
      else: "#{noun} saved and in effect."
  end

  defp verify(socket) do
    case return_path(socket) do
      {:ok, path} ->
        assign(socket, review: :verify, review_return: path, review_trigger: false)

      {:error, :too_large} ->
        assign(socket,
          review: :review,
          review_refusal:
            {nil,
             "Your sign-in has lapsed, and this review is too large to carry through signing " <>
               "in again. Unstage some changes, save, then stage them again."}
        )
    end
  end

  defp assured?(scope) do
    case Access.current(scope) do
      nil -> false
      current -> Access.assured?(current)
    end
  end

  # ── Staging ─────────────────────────────────────────────────────────────

  defp page(socket), do: {socket.assigns.area, socket.assigns.tab}

  # Only a setting drawn on the open page can be staged on it: a generic
  # row, or a key the page's own panel draws.
  defp page_setting(socket, key) do
    {area, tab} = page(socket)

    with true <- ManagedPolicy.visible?(key),
         false <- key in ["extract.decisions", "intelligence.connections"],
         %{area: ^area} = setting when is_nil(tab) or setting.tab == tab <-
           Enum.find(Settings.catalog(), &(&1.key == key)) do
      {:ok, setting}
    else
      _elsewhere -> {:error, :not_on_page}
    end
  end

  defp submitted(%{key: key}, params) when key in @panel_keys and key != "shaping.families",
    do: Controls.submitted_value(%{control: :toggle}, params) |> skip_missing()

  defp submitted(%{key: "shaping.families"}, params),
    do: Controls.submitted_value(%{control: :chips}, params)

  defp submitted(%{control: %{control: :chip_select}}, params),
    do: Controls.submitted_value(%{control: :chips}, params)

  defp submitted(setting, params) do
    case Controls.submitted_value(setting.control, params) do
      {:error, sentence} -> {:error, "Not staged: #{sentence}."}
      other -> skip_missing(other)
    end
  end

  defp skip_missing(:error), do: :skip
  defp skip_missing(other), do: other

  defp cast(key, raw) do
    case Settings.cast(key, raw) do
      {:ok, value} -> {:ok, value}
      {:error, reason} -> {:error, "Not staged: #{Save.describe_failure(reason)}."}
    end
  end

  # Choosing a listed embedding model stages the commit it is pinned to, so
  # one choice completes local fingerprinting; the review lists both and
  # either can be unstaged. A listed pin is cleared for an unlisted model,
  # which it cannot belong to (`Ixway.Intel.Models.revision_for/2`). A
  # revision the environment or host holds is left alone.
  defp stage_companion(socket, "intel.model_repo", repo) do
    with {:ok, setting} <- page_setting(socket, "intel.model_revision"),
         false <- SettingRow.pinned?(setting),
         {:stage, revision} <-
           IntelModels.revision_for(
             repo,
             staged(draft(socket.assigns), setting.key, setting.value)
           ) do
      socket |> clear_error(setting.key) |> stage(setting, revision, nil)
    else
      _keep -> socket
    end
  end

  defp stage_companion(socket, _key, _value), do: socket

  defp stage(socket, setting, value, revision) do
    entry =
      if unchanged?(setting, value),
        do: nil,
        else: %{
          key: setting.key,
          value: value,
          revision: Save.edit_version(revision) || setting.revision,
          order: setting.order
        }

    socket |> put_change(setting.key, entry) |> refresh_review()
  end

  # `nil` removes the key from the open page's draft.
  defp put_change(socket, key, entry) do
    page = page(socket)
    draft = Map.get(socket.assigns.drafts, page, %{})
    draft = if entry, do: Map.put(draft, key, entry), else: Map.delete(draft, key)

    drafts =
      if draft == %{},
        do: Map.delete(socket.assigns.drafts, page),
        else: Map.put(socket.assigns.drafts, page, draft)

    assign(socket, :drafts, drafts)
  end

  # Staging the value in force is no change; nor is resetting a setting
  # nothing has saved.
  defp unchanged?(%{source: source}, :reset), do: source != :store

  defp unchanged?(%{key: "routing.batches_enabled", source: :default}, value)
       when is_boolean(value), do: false

  defp unchanged?(%{value: current}, value), do: same?(current, value)

  defp same?(:infinity, "infinity"), do: true
  defp same?(current, value), do: current == value

  defp unstage_key(socket, key) do
    page = page(socket)
    draft = socket.assigns.drafts |> Map.get(page, %{}) |> Map.delete(key)

    drafts =
      if draft == %{},
        do: Map.delete(socket.assigns.drafts, page),
        else: Map.put(socket.assigns.drafts, page, draft)

    assign(socket, :drafts, drafts)
  end

  defp clear_error(socket, key),
    do: assign(socket, :stage_errors, Map.delete(socket.assigns.stage_errors, key))

  # A change to the draft while the dialog is open re-reads it; a refusal
  # belongs to the draft it was given for.
  defp refresh_review(%{assigns: %{review: nil}} = socket), do: socket
  defp refresh_review(socket), do: assign(socket, review: :review, review_refusal: nil)

  defp ordered(draft), do: draft |> Map.values() |> Enum.sort_by(& &1.order)

  # ── Carrying a draft through sign-in ───────────────────────────────────

  @doc """
  The page's address with its draft encrypted into it, bound to the account
  and good for half an hour, for the verification step's return.
  """
  @spec return_path(socket :: Phoenix.LiveView.Socket.t()) ::
          {:ok, String.t()} | {:error, :too_large}
  def return_path(socket) do
    {area, tab} = page(socket)

    changes = Enum.map(ordered(draft(socket.assigns)), &carried/1)

    payload =
      :erlang.term_to_binary(
        {:verify, socket.assigns.current_scope.user.id, {area, tab}, changes},
        compressed: 9
      )

    token = Plug.Crypto.encrypt(secret(socket), @salt, payload, max_age: @max_age)

    if byte_size(token) <= @max_token,
      do: {:ok, IxwayWeb.Configure.tab_path(area, tab, draft: token)},
      else: {:error, :too_large}
  end

  @doc "Carries supported staged rows back to review after a browser session ends."
  @spec timeout_path(socket :: Phoenix.LiveView.Socket.t()) ::
          {:ok, String.t(), boolean()} | {:error, :unavailable} | :none
  def timeout_path(%{assigns: %{drafts: drafts}} = socket) when map_size(drafts) > 0 do
    {area, tab} = page(socket)
    draft = draft(socket.assigns)

    supported =
      for setting <- Settings.definitions(),
          change = draft[setting.key],
          recoverable?(setting, change),
          do: carried(change)

    partial? = length(supported) != map_size(draft) or map_size(drafts) > 1
    account = socket.assigns.current_scope.user.id
    payload = :erlang.term_to_binary({:timeout, account, {area, tab}, supported}, compressed: 9)
    token = Plug.Crypto.encrypt(secret(socket), @salt, payload, max_age: @max_age)

    if supported != [] and byte_size(token) <= @max_timeout_token,
      do: {:ok, IxwayWeb.Configure.tab_path(area, tab, draft: token), partial?},
      else: {:error, :unavailable}
  end

  def timeout_path(_socket), do: :none

  defp recoverable?(%{control: %{control: :secret}}, _change), do: false
  defp recoverable?(_setting, %{value: :reset}), do: true

  defp recoverable?(%{control: %{control: control}}, %{value: _value}),
    do: control in @timeout_controls

  defp recoverable?(_setting, _change), do: false

  @doc """
  Whether `token` has the shape `return_path/1` writes, for
  `IxwayWeb.UserAuth.safe_return_to/1`. It says nothing of whether the
  token decrypts.
  """
  @spec token?(token :: term()) :: boolean()
  def token?(token),
    do:
      is_binary(token) and byte_size(token) <= @max_token and
        Regex.match?(~r/\A[A-Za-z0-9_\-\.]+\z/, token)

  @doc """
  Restores the account's draft on its page. An explicit verification can
  resume the requested Save. Browser timeout returns to review.
  """
  @spec restore(socket :: Phoenix.LiveView.Socket.t(), token :: String.t()) ::
          Phoenix.LiveView.Socket.t()
  def restore(socket, token) do
    with true <- token?(token),
         {:ok, payload} <- Plug.Crypto.decrypt(secret(socket), @salt, token, max_age: @max_age) do
      restore_payload(socket, Plug.Crypto.non_executable_binary_to_term(payload, [:safe]))
    else
      _invalid -> invalid_return(socket)
    end
  end

  defp restore_payload(socket, {purpose, user_id, page, changes})
       when purpose in [:timeout, :verify] and is_list(changes) do
    with true <- socket.assigns.current_scope.user.id == user_id and page(socket) == page,
         {:ok, socket, complete?} <- put_draft(socket, changes) do
      socket |> continue_review(purpose, complete?) |> clear_return()
    else
      _invalid -> invalid_return(socket)
    end
  end

  # Older explicit Save continuations omitted the page. Its catalogue rows
  # can identify the intended page. Objects need the newer page-bound payload.
  defp restore_payload(socket, {user_id, changes}) when is_list(changes) do
    page = page(socket)
    catalog = Map.new(Settings.definitions(), &{&1.key, &1})

    if changes != [] and Enum.all?(changes, &legacy_on_page?(&1, catalog, page)),
      do: restore_payload(socket, {:verify, user_id, page, changes}),
      else: invalid_return(socket)
  end

  defp restore_payload(socket, _invalid), do: invalid_return(socket)

  defp legacy_on_page?({key, _value, _revision}, catalog, {area, tab}) do
    case catalog[key] do
      %{area: ^area} = setting -> is_nil(tab) or setting.tab == tab
      _ -> false
    end
  end

  defp legacy_on_page?(_change, _catalog, _page), do: false

  defp continue_review(socket, :verify, true) do
    if connected?(socket), do: send(self(), :resume_review)
    socket
  end

  defp continue_review(socket, _purpose, _complete?), do: assign(socket, review: :review)

  defp invalid_return(socket),
    do: put_flash(socket, :error, "That saved review could not be restored. Nothing was saved.")

  defp clear_return(socket) do
    if connected?(socket) do
      push_patch(socket,
        to: IxwayWeb.Configure.tab_path(socket.assigns.area, socket.assigns.tab),
        replace: true
      )
    else
      socket
    end
  end

  defp carried(%{object: module} = change),
    do: {:object, change.key, module, change.payload, change.revision, change.order}

  defp carried(change), do: {change.key, change.value, change.revision}

  defp put_draft(socket, changes) do
    catalog = Map.new(Settings.catalog(), &{&1.key, &1})
    {area, tab} = page(socket)

    draft =
      for change <- changes, entry = restored(change, catalog, area, tab), into: %{} do
        {entry.key, entry}
      end

    if draft == %{} do
      :empty
    else
      socket = assign(socket, :drafts, Map.put(socket.assigns.drafts, page(socket), draft))
      {:ok, socket, map_size(draft) == length(changes)}
    end
  end

  defp restored({:object, key, module, payload, revision, order}, _catalog, _area, _tab)
       when is_binary(key) and is_atom(module) and is_integer(order) do
    if review_object?(module),
      do: %{key: key, object: module, payload: payload, revision: revision, order: order}
  end

  defp restored({key, value, revision}, catalog, area, tab) do
    case catalog[key] do
      %{area: ^area} = setting when is_nil(tab) or setting.tab == tab ->
        if ManagedPolicy.visible?(key),
          do: %{key: key, value: value, revision: revision, order: setting.order}

      _elsewhere ->
        nil
    end
  end

  defp restored(_change, _catalog, _area, _tab), do: nil

  defp review_object?(module) do
    Code.ensure_loaded?(module) and
      IxwayWeb.Configure.ReviewObject in List.flatten(
        Keyword.get_values(module.module_info(:attributes), :behaviour)
      )
  end

  defp secret(socket), do: socket.endpoint.config(:secret_key_base)

  # ── The review bar and dialog ──────────────────────────────────────────

  @doc """
  The rows the review dialog lists: each change's label, scope, before and
  after in the control's own terms, and the consequences it declares.
  """
  @spec entries(draft :: map()) :: [map()]
  def entries(draft) do
    catalog = Map.new(Settings.catalog(), &{&1.key, &1})

    for change <- ordered(Map.filter(draft, &visible_change?/1)),
        entry = entry(change, catalog[change.key]),
        entry != nil do
      entry
    end
  end

  defp entry(%{object: module} = change, _setting) do
    shown = module.review_entry(change)

    %{
      key: change.key,
      dom: object_dom(change.key),
      label: shown.label,
      scope: shown.scope,
      before: shown.before,
      after: shown.after,
      consequences: Map.get(shown, :consequences, [])
    }
  end

  defp entry(_change, nil), do: nil

  defp entry(change, setting) do
    %{
      key: change.key,
      dom: SettingRow.dom_key(change.key),
      label: setting.label,
      scope: setting.control.scope,
      before: SettingPresentation.before_text(setting),
      after: SettingPresentation.after_text(setting, change.value),
      consequences: SettingPresentation.review_consequences(setting, change.value)
    }
  end

  @doc "The DOM id fragment of a staged object change's key."
  @spec object_dom(key :: String.t()) :: String.t()
  def object_dom(key), do: String.replace(key, ~r/[^A-Za-z0-9_-]/, "-")

  attr :id, :string, default: "review-bar"
  attr :count, :integer, required: true
  attr :label, :string, required: true, doc: "the page the draft belongs to"
  attr :others, :integer, default: 0, doc: "changes staged on the area's other pages"

  attr :problem, :string,
    default: nil,
    doc: "why Save would be refused, when the page can tell before saving"

  attr :guard, :boolean,
    default: true,
    doc: "ask before leaving the page (false only in the design catalog)"

  @doc """
  The review bar, pinned to the bottom of a page holding a draft: the count,
  then Discard, Review and Save. A page that can tell a save would be refused
  passes `problem`, so the reason sits beside Save wherever the reader has
  scrolled.
  """
  @spec bar(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def bar(assigns) do
    ~H"""
    <div
      id={@id}
      class="ix-review-bar"
      role="region"
      aria-label="Unsaved changes"
      phx-hook={@guard && "ReviewGuard"}
      data-count={@count}
    >
      <span id={"#{@id}-count"} class="ix-review-count">
        ● {@count} unsaved {if @count == 1, do: "change", else: "changes"}
      </span>
      <span class="ix-review-where">
        {@label}<span :if={@others > 0}> · {@others} more on other tabs</span>
      </span>
      <div class="ix-review-actions">
        <button
          id={"#{@id}-discard"}
          type="button"
          class="btn btn-ghost btn-sm"
          phx-click="discard_draft"
        >
          Discard
        </button>
        <button
          id={"#{@id}-review"}
          type="button"
          class="btn btn-outline btn-sm"
          phx-click="open_review"
        >
          Review
        </button>
        <button
          id={"#{@id}-save"}
          type="button"
          class="btn btn-primary btn-sm"
          phx-click="save_draft"
        >
          Save
        </button>
      </div>
      <p :if={@problem} id={"#{@id}-problem"} role="alert" class="ix-review-problem">
        <.icon name="hero-exclamation-triangle" class="size-4 shrink-0" />
        <span>Save would be refused: {@problem}</span>
      </p>
    </div>
    """
  end

  attr :mode, :atom, required: true, doc: ":review or :verify"
  attr :entries, :list, required: true
  attr :refusal, :any, default: nil
  attr :return_to, :string, default: nil
  attr :trigger, :boolean, default: false
  attr :scope, :any, required: true

  @doc """
  The review dialog: each change as before → after with its scope and
  consequences; on a lapsed sign-in, the verification step in place.
  """
  @spec dialog(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def dialog(assigns) do
    user = assigns.scope.user

    assigns =
      assign(assigns,
        count: length(assigns.entries),
        refused_key: elem(assigns.refusal || {nil, nil}, 0),
        refusal_text: elem(assigns.refusal || {nil, nil}, 1),
        email: user.email,
        external?: user.identity_source == "external",
        password?: is_binary(user.hashed_password),
        enrollment?: assigns.mode == :verify && Assurance.needs_enrollment?(assigns.scope),
        authenticator?: not is_nil(user.totp_secret)
      )

    ~H"""
    <IxwayWeb.DashboardComponents.editor_surface
      id="review-dialog"
      title={"Review #{@count} #{if @count == 1, do: "Change", else: "Changes"}"}
      subtitle="Nothing is saved until you save."
      narrow
      cancel={JS.push("close_review")}
      error={@refusal_text}
    >
      <ol id="review-changes" class="ix-review-list">
        <li
          :for={entry <- @entries}
          id={"review-#{entry.dom}"}
          class={["ix-review-change", entry.key == @refused_key && "is-refused"]}
        >
          <div class="ix-review-line">
            <span class="ix-review-label">{entry.label}</span>
            <span class="ix-review-values">
              <span class="ix-review-before">{entry.before}</span>
              <span aria-hidden="true">→</span><span class="sr-only">to</span>
              <span class="ix-review-after">{entry.after}</span>
            </span>
            <button
              type="button"
              id={"review-unstage-#{entry.dom}"}
              class="btn btn-ghost btn-xs"
              phx-click="unstage_setting"
              phx-value-key={entry.key}
            >
              Unstage
            </button>
          </div>
          <p
            :if={entry.key == @refused_key}
            id={"review-refused-#{entry.dom}"}
            class="ix-review-refused"
          >
            Not saved: {@refusal_text}
          </p>
          <p
            :for={line <- entry.consequences}
            class="ix-review-consequence"
            data-consequence={entry.key}
          >
            <.icon name="hero-exclamation-triangle" class="size-3.5 shrink-0" />{line}
          </p>
        </li>
      </ol>

      <div :if={@mode == :review} class="ix-review-footer">
        <button type="button" class="btn btn-ghost btn-sm" phx-click="close_review">
          Keep editing
        </button>
        <button
          id="review-dialog-save"
          type="button"
          class="btn btn-primary btn-sm"
          phx-click="save_draft"
        >
          Save {@count} {if @count == 1, do: "change", else: "changes"}
        </button>
      </div>

      <section :if={@mode == :verify} id="review-verify" class="ix-review-verify">
        <p class="ix-review-consequence">
          <.icon name="hero-lock-closed" class="size-3.5 shrink-0" />
          {cond do
            @external? ->
              "Complete recent multi-factor verification with your identity provider to save these changes. Your draft is kept while you verify."

            @enrollment? ->
              "Your organization requires an authenticator. Set one up in Account settings to return and save these changes."

            true ->
              "Verify your sign-in to save these changes. Your draft is kept while you verify."
          end}
        </p>
        <.form
          :if={!@enrollment? && !@external? && @password?}
          for={%{}}
          as={:user}
          id="review-verify-form"
          action={~p"/users/log-in"}
          phx-submit="verify_review"
          phx-trigger-action={@trigger}
          data-review-verify
        >
          <input type="hidden" name="user[email]" value={@email} />
          <input type="hidden" name="user[return_to]" value={@return_to} />
          <label class="ix-field" for="review-verify-password">
            <span class="label">Password</span>
            <input
              id="review-verify-password"
              name="user[password]"
              type="password"
              autocomplete="current-password"
              required
              class="input input-sm w-full"
            />
          </label>
          <label :if={@authenticator?} class="ix-field" for="review-verify-code">
            <span class="label">Authenticator code</span>
            <input
              id="review-verify-code"
              name="user[totp_code]"
              type="text"
              inputmode="numeric"
              autocomplete="one-time-code"
              required
              class="input input-sm w-full"
            />
          </label>
          <div class="ix-review-footer">
            <.link
              href={IxwayWeb.UserAuth.login_path(@return_to)}
              class="btn btn-ghost btn-sm"
              data-review-verify
            >
              Use another sign-in
            </.link>
            <button id="review-verify-submit" class="btn btn-primary btn-sm">
              Verify and save
            </button>
          </div>
        </.form>
        <div :if={@enrollment? || @external? || !@password?} class="ix-review-footer">
          <.link
            :if={@enrollment?}
            id="review-verify-enroll"
            href={IxwayWeb.UserAuth.security_path(@return_to)}
            class="btn btn-primary btn-sm"
            data-review-verify
          >
            Set up authenticator in Account settings
          </.link>
          <.link
            :if={@external?}
            id="review-verify-oidc"
            href={~p"/auth/oidc_step_up?#{%{return_to: @return_to}}"}
            class="btn btn-primary btn-sm"
            data-review-verify
          >
            Verify with your identity provider
          </.link>
          <.link
            :if={!@enrollment? && !@external?}
            id="review-verify-sign-in"
            href={IxwayWeb.UserAuth.login_path(@return_to)}
            class="btn btn-primary btn-sm"
            data-review-verify
          >
            Sign in again and save
          </.link>
        </div>
      </section>
    </IxwayWeb.DashboardComponents.editor_surface>
    """
  end
end
