defmodule IxwayWeb.BillingLive do
  @moduledoc """
  Price approvals: review and approval of immutable financial documents.

  In hosted mode a route price saved on Model Pricing arrives here as a
  proposal for customer and platform approval. Savings agreements,
  statements and adjustments are retired kinds (ADR-0303): this page lists
  any an earlier release recorded, shows an active statement's
  reconciliation status, and can retire one, but cannot propose, approve or
  activate them. Route prices are proposed from Model Pricing, so the page
  has no proposal form of its own.
  """
  use IxwayWeb, :live_view
  alias Ixway.Billing.{Authority, Governance, Statements, Terms}
  alias IxwayWeb.ScopeLine

  @impl true
  def mount(_, _, socket) do
    actor = Authority.user(socket.assigns.current_scope.user.id)
    scopes = scope_options(actor)

    {:ok,
     socket
     |> assign(
       page_title: "Price approvals",
       actor: actor,
       scopes: scopes,
       scope_id: scopes |> List.first() |> scope_id(),
       selected: nil
     )
     |> load()}
  end

  defp scope_options(actor) do
    if Authority.hosted?(),
      do: Enum.map(Authority.scopes(actor), &{&1, &1}),
      else: Enum.map(Ixway.Admin.list_projects(), &{&1.name, &1.id})
  end

  defp scope_id(nil), do: nil
  defp scope_id({_, id}), do: id

  defp load(socket) do
    docs =
      case Governance.list(socket.assigns.scope_id, socket.assigns.actor) do
        {:ok, docs} -> docs
        _ -> []
      end

    assign(socket, documents: docs, read_at: DateTime.utc_now())
  end

  defp authorized_handle_event("scope", %{"scope_id" => scope}, socket) do
    if Enum.any?(socket.assigns.scopes, &(elem(&1, 1) == scope)),
      do: {:noreply, socket |> assign(scope_id: scope, selected: nil) |> load()},
      else: {:noreply, put_flash(socket, :error, "Financial scope unavailable.")}
  end

  defp authorized_handle_event("inspect", %{"id" => id}, socket) do
    case Governance.get(socket.assigns.scope_id, id, socket.assigns.actor) do
      {:ok, doc} -> {:noreply, assign(socket, selected: presentation(doc, socket.assigns.actor))}
      error -> failure(socket, error)
    end
  end

  defp authorized_handle_event(
         "transition",
         %{"id" => id, "action" => action, "revision" => revision},
         socket
       ) do
    case Governance.transition(
           socket.assigns.scope_id,
           id,
           action,
           revision,
           socket.assigns.actor
         ) do
      {:ok, doc} ->
        {:noreply,
         socket
         |> load()
         |> assign(selected: presentation(doc, socket.assigns.actor))
         |> put_flash(:info, "Approval recorded.")}

      error ->
        failure(socket, error)
    end
  end

  defp failure(socket, {:error, reason}) when is_atom(reason),
    do: {:noreply, put_flash(socket, :error, "Financial action refused: #{reason}.")}

  defp failure(socket, _),
    do:
      {:noreply, put_flash(socket, :error, "Check the complete document and required evidence.")}

  defp presentation(doc, actor),
    do:
      Statements.present(doc, actor)
      |> Map.put(
        "events",
        Enum.map(
          Governance.events(doc.id),
          &Map.take(&1, [:action, :actor, :authority_mode, :revision, :inserted_at])
        )
      )

  # A retired kind (ADR-0303) can only be retired; `Governance` refuses the rest.
  defp actions(%{kind: kind} = doc) do
    retired = kind in Terms.retired_kinds()

    case doc.state do
      "proposed" when retired -> ["retire"]
      "approved" when retired -> ["retire"]
      "proposed" -> ~w(customer_approve platform_approve retire)
      "approved" -> ~w(activate retire)
      "active" when kind in ~w(tariff agreement) -> ["retire"]
      _ -> []
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:billing}
    >
      <div class="space-y-6">
        <.page_heading
          title="Price approvals"
          scope={ScopeLine.read(nil, {length(@documents), "document"}, @read_at)}
        >
          <:info label="About price approvals">
            Review a complete route price proposal before approving its revision. Activation needs
            customer and platform approval. Route prices are proposed from Model Pricing. Savings
            agreements, statements and adjustments from earlier releases are listed for reading
            and can be retired; no new ones can be made.
          </:info>
        </.page_heading>
        <Layouts.page_tabs active={:billing} />
        <p :if={@scopes == []} id="billing-no-access">
          No financial scopes are granted to this account.
        </p>
        <form :if={@scopes != []} phx-change="scope" id="billing-scope">
          <.input
            name="scope_id"
            value={@scope_id}
            type="select"
            label="Project financial scope"
            options={@scopes}
          />
        </form>
        <p :if={Authority.hosted?()} class="text-sm">
          Hosted: separate customer and platform approvers. The operator manages permissions.
        </p>
        <.link navigate={~p"/routing#route-inspector"} class="link">Review route prices</.link>
        <%!-- drill: none — each row opens its complete document and approval history in place --%>
        <.live_component
          module={IxwayWeb.DataTable}
          id="billing-documents"
          rows={@documents}
          row_id={& &1.id}
        >
          <:col :let={doc} label="Document" sort={:kind}>
            <.chip id={"billing-kind-#{doc.id}"} value={doc.kind} />
            <div class="text-xs break-all">{doc.id}</div>
          </:col>
          <:col :let={doc} label="Status" sort={:state}>
            <.status_badge id={"billing-state-#{doc.id}"} status={doc.state} kind={:document} />
          </:col>
          <:col :let={doc} label="Revision" sort={:revision} class="font-mono text-xs">
            {String.slice(doc.revision, 0, 12)}
          </:col>
          <:col :let={doc} label="Review">
            <span class="inline-flex flex-wrap gap-1">
              <button phx-click="inspect" phx-value-id={doc.id} class="btn btn-sm">Inspect</button>
              <button
                :for={action <- actions(doc)}
                :if={Authority.allowed?(@actor, @scope_id, action)}
                phx-click="transition"
                phx-value-id={doc.id}
                phx-value-action={action}
                phx-value-revision={doc.revision}
                data-confirm={"Record #{String.replace(action, "_", " ")} for this revision?"}
                class="btn btn-sm btn-outline"
              >{String.replace(action, "_", " ")}</button>
            </span>
          </:col>
        </.live_component>
        <section :if={@selected} id="billing-selected">
          <h2 class="text-lg font-medium">Complete document and approval history</h2>
          <pre class="text-xs whitespace-pre-wrap break-all">{Jason.encode!(@selected, pretty: true)}</pre>
        </section>
      </div>
    </Layouts.app>
    """
  end

  @impl true
  def handle_event(event, params, socket) do
    IxwayWeb.AccessPolicy.event(__MODULE__, event, params, socket, fn params, socket ->
      authorized_handle_event(event, params, socket)
    end)
  end
end
