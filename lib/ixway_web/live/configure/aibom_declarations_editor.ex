defmodule IxwayWeb.Configure.AIBOMDeclarationsEditor do
  @moduledoc """
  Settings › Data & Privacy › Bill of materials: the operator's
  declarations the AI bill of materials cites (`Ixway.Operator.AIBOMDeclarations`,
  ADR-0297).

  Two forms stage object changes in the page's review draft
  (`IxwayWeb.Configure.Review.stage_object/2`); Save writes them through
  `Ixway.Operator.Settings.put_checked/5`, which checks `configure_privacy`
  and the revision each was staged against, and records the setting change.

    * **Author and subject**: the organization, the subject system and the
      default sharing marking (`aibom.document`). Application entries the
      document already holds are kept as they are.
    * **Supplier declarations**: one row per backend (`aibom.suppliers`),
      each with region, retention, training use, classification, a
      self-hosted backend's supplier and terms, each with its evidence.
      Saving binds the declaration to the backend's provider and endpoint
      as configured now. A declaration whose backend is no longer
      configured is listed as such, with Remove; deleting a backend never
      deletes its declaration. Per-model licence overrides a declaration
      already holds are kept.

  Several edits to one document before Save accumulate in one staged change,
  so they commit as one write at one revision.
  """

  use IxwayWeb, :html

  alias Ixway.Gateway.Registry
  alias Ixway.Observe.AIBOM.Sources
  alias Ixway.Operator.{AIBOMDeclarations, Settings}
  alias IxwayWeb.Configure.Review

  @behaviour IxwayWeb.Configure.ReviewObject

  @keys %{"aibom.document" => "aibom:document", "aibom.suppliers" => "aibom:suppliers"}

  @doc "The events the editor answers."
  @spec events() :: [String.t()]
  def events, do: ~w(aibom_document aibom_supplier aibom_remove)

  @doc "What the editor reads: both documents, their revisions and the configured backends."
  @spec load() :: map()
  def load do
    current = AIBOMDeclarations.current()

    %{
      document: current.document,
      suppliers: current.suppliers,
      revisions: %{
        "aibom.document" => Settings.revision("aibom.document"),
        "aibom.suppliers" => Settings.revision("aibom.suppliers")
      },
      backends: Registry.backends() |> Enum.map(& &1.id) |> Enum.sort()
    }
  end

  ## Review object

  @impl IxwayWeb.Configure.ReviewObject
  def review_entry(%{payload: payload}) do
    %{
      label: label(payload.key),
      scope: "Instance",
      before: payload.before,
      after: payload.after,
      consequences: [
        "Bills read from now on cite it with the basis Declared. Ixway neither uses nor checks it."
      ]
    }
  end

  @impl IxwayWeb.Configure.ReviewObject
  def commit(scope, %{payload: payload, revision: revision}),
    do: Settings.put_checked(scope, payload.key, payload.value, revision, "browser")

  defp label("aibom.document"), do: "Bill of materials · author and subject"
  defp label("aibom.suppliers"), do: "Bill of materials · supplier declarations"

  ## Events

  @doc "Stages a document or supplier edit, or a supplier removal."
  @spec handle_event(String.t(), map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_event("aibom_document", %{"document" => form}, socket) do
    current = staged(socket, "aibom.document")

    document =
      %{
        "organization" =>
          compact(%{"name" => blank(form["org_name"]), "url" => blank(form["org_url"])}),
        "subject" =>
          compact(%{
            "name" => blank(form["subject_name"]),
            "version" => blank(form["subject_version"]),
            "intended_use" => blank(form["intended_use"]),
            "description" => blank(form["description"])
          }),
        "default_tlp" => blank(form["default_tlp"]),
        "applications" => current["applications"]
      }
      |> compact()

    stage(socket, "aibom.document", document, :document)
  end

  def handle_event("aibom_supplier", %{"supplier" => %{"backend" => backend} = form}, socket) do
    suppliers = staged(socket, "aibom.suppliers")
    previous = Map.get(suppliers, backend, %{})

    entry =
      %{
        "region" => with_evidence(%{"value" => blank(form["region"])}, form, "region", "value"),
        "retention" =>
          with_evidence(
            %{"summary" => blank(form["retention"]), "days" => days(form["retention_days"])},
            form,
            "retention",
            "summary"
          ),
        "training_use" =>
          with_evidence(
            %{"value" => blank(form["training_use"]), "note" => blank(form["training_note"])},
            form,
            "training",
            "value"
          ),
        "classification" =>
          with_evidence(
            %{"value" => blank(form["classification"])},
            form,
            "classification",
            "value"
          ),
        "supplier" =>
          with_evidence(
            %{"name" => blank(form["supplier_name"]), "url" => blank(form["supplier_url"])},
            form,
            "supplier",
            "name"
          ),
        "terms" =>
          with_evidence(
            %{
              "name" => blank(form["terms_name"]),
              "url" => blank(form["terms_url"]),
              "models" => get_in(previous, ["terms", "models"])
            },
            form,
            "terms",
            "name"
          ),
        "bound" => bound(backend, previous)
      }
      |> compact()

    suppliers =
      if Map.keys(entry) -- ["bound"] == [],
        do: Map.delete(suppliers, backend),
        else: Map.put(suppliers, backend, entry)

    stage(socket, "aibom.suppliers", suppliers, :suppliers)
  end

  def handle_event("aibom_remove", %{"backend" => backend}, socket) do
    suppliers = socket |> staged("aibom.suppliers") |> Map.delete(backend)
    stage(socket, "aibom.suppliers", suppliers, :suppliers)
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # The bound a saved declaration records: the backend as configured now,
  # or, for a backend no longer configured, what the declaration recorded.
  defp bound(backend, previous) do
    case Sources.backend(backend) do
      nil -> previous["bound"]
      configured -> AIBOMDeclarations.bound(configured)
    end
  end

  defp stage(socket, key, value, kind) do
    case AIBOMDeclarations.validate({kind, value}) do
      {:ok, value} ->
        aibom = socket.assigns.aibom
        stored = Map.fetch!(aibom, kind)
        review_key = Map.fetch!(@keys, key)

        socket =
          if value == stored do
            Review.unstage(socket, review_key)
          else
            Review.stage_object(socket, %{
              key: review_key,
              object: __MODULE__,
              revision: aibom.revisions[key],
              payload: %{
                key: key,
                value: value,
                before: summary(kind, stored),
                after: summary(kind, value)
              }
            })
          end

        {:noreply, assign(socket, :aibom_error, nil)}

      {:error, sentence} ->
        {:noreply, assign(socket, :aibom_error, "Not staged: " <> sentence <> ".")}
    end
  end

  @doc "The document as the open page's draft holds it, else as stored."
  @spec staged(Phoenix.LiveView.Socket.t() | map(), String.t()) :: map()
  def staged(%Phoenix.LiveView.Socket{assigns: assigns}, key), do: staged(assigns, key)

  def staged(assigns, key) do
    case assigns |> Review.draft() |> Map.get(Map.fetch!(@keys, key)) do
      %{payload: %{value: value}} -> value
      nil -> stored(assigns, key)
    end
  end

  defp stored(%{aibom: aibom}, "aibom.document"), do: aibom.document
  defp stored(%{aibom: aibom}, "aibom.suppliers"), do: aibom.suppliers

  defp summary(:document, document) do
    [
      get_in(document, ["organization", "name"]) || "no author",
      get_in(document, ["subject", "name"]) || "no subject",
      document["default_tlp"] || "default marking AMBER"
    ]
    |> Enum.join(" · ")
  end

  defp summary(:suppliers, suppliers) when map_size(suppliers) == 0, do: "none"

  defp summary(:suppliers, suppliers),
    do: suppliers |> Map.keys() |> Enum.sort() |> Enum.join(", ")

  defp with_evidence(value, form, prefix, required) do
    case blank(value[required]) do
      nil ->
        nil

      _present ->
        evidence =
          compact(%{
            "ref" => blank(form[prefix <> "_ref"]),
            "as_of" => blank(form[prefix <> "_as_of"])
          })

        value |> Map.put("evidence", if(evidence == %{}, do: nil, else: evidence)) |> compact()
    end
  end

  defp days(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {days, ""} -> days
      _blank_or_invalid -> blank(value)
    end
  end

  defp days(_value), do: nil

  defp blank(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: String.trim(value))

  defp blank(value), do: value

  defp compact(map) when is_map(map) do
    map
    |> Enum.reject(fn {_k, v} -> is_nil(v) or v == %{} end)
    |> Map.new()
  end

  ## Rendering

  attr :aibom, :map, required: true
  attr :drafts, :map, required: true
  attr :area, :string, required: true
  attr :tab, :any, default: nil
  attr :error, :string, default: nil
  attr :can_manage, :boolean, required: true

  @doc "The Bill of materials section of Data & Privacy."
  @spec section(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def section(assigns) do
    document = staged(assigns, "aibom.document")
    suppliers = staged(assigns, "aibom.suppliers")
    configured = MapSet.new(assigns.aibom.backends)

    rows =
      (assigns.aibom.backends ++ Map.keys(suppliers))
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.map(fn id ->
        %{
          id: id,
          entry: Map.get(suppliers, id, %{}),
          configured?: MapSet.member?(configured, id)
        }
      end)

    assigns =
      assign(assigns,
        document: document,
        rows: rows,
        tlps: AIBOMDeclarations.tlp_values(),
        training: AIBOMDeclarations.training_uses(),
        classifications: AIBOMDeclarations.classifications()
      )

    ~H"""
    <.panel
      id="bill-of-materials"
      title="Bill of materials"
      subtitle="Sources the bill cites"
    >
      <:info label="About bill of materials declarations">
        What you state about the bill and each backend's supplier, marked Declared with its
        evidence. Ixway neither uses nor checks them. Name an organization, never a person. A
        supplier declaration records its backend's provider and endpoint, so a later change shows.
      </:info>
      <div class="ix-panel-body space-y-6">
        <p :if={@error} id="aibom-declarations-error" role="alert" class="text-sm text-error">
          {@error}
        </p>

        <form id="aibom-document-form" phx-submit="aibom_document" class="space-y-3">
          <h3 class="text-sm font-semibold">Author and subject</h3>
          <div class="grid gap-3 sm:grid-cols-2">
            <.input
              id="aibom-org-name"
              name="document[org_name]"
              label="Organization"
              value={get_in(@document, ["organization", "name"])}
              disabled={!@can_manage}
            />
            <.input
              id="aibom-org-url"
              name="document[org_url]"
              label="Organization URL"
              value={get_in(@document, ["organization", "url"])}
              disabled={!@can_manage}
            />
            <.input
              id="aibom-subject-name"
              name="document[subject_name]"
              label="Subject system"
              value={get_in(@document, ["subject", "name"])}
              disabled={!@can_manage}
            />
            <.input
              id="aibom-subject-version"
              name="document[subject_version]"
              label="Subject version"
              value={get_in(@document, ["subject", "version"])}
              disabled={!@can_manage}
            />
          </div>
          <.input
            id="aibom-intended-use"
            name="document[intended_use]"
            type="textarea"
            label="Intended use"
            value={get_in(@document, ["subject", "intended_use"])}
            disabled={!@can_manage}
          />
          <.input
            id="aibom-description"
            name="document[description]"
            type="textarea"
            label="Description"
            value={get_in(@document, ["subject", "description"])}
            disabled={!@can_manage}
          />
          <.input
            id="aibom-default-tlp"
            name="document[default_tlp]"
            type="select"
            label="Default sharing marking"
            prompt="Not declared (AMBER)"
            options={Enum.map(@tlps, &{tlp_label(&1), &1})}
            value={@document["default_tlp"]}
            disabled={!@can_manage}
          />
          <button :if={@can_manage} id="aibom-document-stage" type="submit" class="btn btn-sm">
            Stage
          </button>
        </form>

        <div class="space-y-2">
          <h3 class="text-sm font-semibold">Supplier declarations</h3>
          <p class="text-xs text-muted">
            One per backend, bound to its provider and endpoint when saved.
          </p>
          <ul id="aibom-suppliers" class="divide-y divide-base-300 rounded-box border border-base-300">
            <li :for={row <- @rows} id={"aibom-backend-#{dom(row.id)}"} class="p-3">
              <details>
                <summary class="flex cursor-pointer flex-wrap items-center gap-2">
                  <span class="font-medium break-all">{row.id}</span>
                  <span
                    :if={!row.configured?}
                    id={"aibom-supplier-orphan-#{dom(row.id)}"}
                    class="badge badge-ghost badge-sm"
                  >
                    No longer configured
                  </span>
                  <span class="text-xs text-muted">{row_summary(row.entry)}</span>
                </summary>
                <form
                  id={"aibom-supplier-form-#{dom(row.id)}"}
                  phx-submit="aibom_supplier"
                  class="mt-3 space-y-3"
                >
                  <input type="hidden" name="supplier[backend]" value={row.id} />
                  <.field_with_evidence
                    row={row}
                    prefix="region"
                    label="Hosting region"
                    name="region"
                    value={get_in(row.entry, ["region", "value"])}
                    evidence={get_in(row.entry, ["region", "evidence"])}
                    disabled={!@can_manage}
                  />
                  <.field_with_evidence
                    row={row}
                    prefix="retention"
                    label="Data retention"
                    name="retention"
                    value={get_in(row.entry, ["retention", "summary"])}
                    evidence={get_in(row.entry, ["retention", "evidence"])}
                    disabled={!@can_manage}
                  >
                    <.input
                      id={"aibom-retention-days-#{dom(row.id)}"}
                      name="supplier[retention_days]"
                      label="Retention days"
                      value={get_in(row.entry, ["retention", "days"])}
                      disabled={!@can_manage}
                    />
                  </.field_with_evidence>
                  <div class="grid gap-3 sm:grid-cols-3">
                    <.input
                      id={"aibom-training-#{dom(row.id)}"}
                      name="supplier[training_use]"
                      type="select"
                      label="Training use"
                      prompt="Not declared"
                      options={Enum.map(@training, &{String.replace(&1, "_", " "), &1})}
                      value={get_in(row.entry, ["training_use", "value"])}
                      disabled={!@can_manage}
                    />
                    <.input
                      id={"aibom-training-note-#{dom(row.id)}"}
                      name="supplier[training_note]"
                      label="Training note"
                      value={get_in(row.entry, ["training_use", "note"])}
                      disabled={!@can_manage}
                    />
                    <.evidence_inputs
                      row={row}
                      prefix="training"
                      evidence={get_in(row.entry, ["training_use", "evidence"])}
                      disabled={!@can_manage}
                    />
                  </div>
                  <.field_with_evidence
                    row={row}
                    prefix="classification"
                    label="Data classification"
                    name="classification"
                    value={get_in(row.entry, ["classification", "value"])}
                    evidence={get_in(row.entry, ["classification", "evidence"])}
                    list="aibom-classifications"
                    disabled={!@can_manage}
                  />
                  <.field_with_evidence
                    row={row}
                    prefix="supplier"
                    label="Supplier organization (self-hosted)"
                    name="supplier_name"
                    value={get_in(row.entry, ["supplier", "name"])}
                    evidence={get_in(row.entry, ["supplier", "evidence"])}
                    disabled={!@can_manage}
                  >
                    <.input
                      id={"aibom-supplier-url-#{dom(row.id)}"}
                      name="supplier[supplier_url]"
                      label="Supplier URL"
                      value={get_in(row.entry, ["supplier", "url"])}
                      disabled={!@can_manage}
                    />
                  </.field_with_evidence>
                  <.field_with_evidence
                    row={row}
                    prefix="terms"
                    label="Terms or licence"
                    name="terms_name"
                    value={get_in(row.entry, ["terms", "name"])}
                    evidence={get_in(row.entry, ["terms", "evidence"])}
                    disabled={!@can_manage}
                  >
                    <.input
                      id={"aibom-terms-url-#{dom(row.id)}"}
                      name="supplier[terms_url]"
                      label="Terms URL"
                      value={get_in(row.entry, ["terms", "url"])}
                      disabled={!@can_manage}
                    />
                  </.field_with_evidence>
                  <div :if={@can_manage} class="flex flex-wrap gap-2">
                    <button
                      id={"aibom-supplier-stage-#{dom(row.id)}"}
                      type="submit"
                      class="btn btn-sm"
                    >
                      Stage
                    </button>
                    <button
                      :if={row.entry != %{}}
                      id={"aibom-supplier-remove-#{dom(row.id)}"}
                      type="button"
                      phx-click="aibom_remove"
                      phx-value-backend={row.id}
                      class="btn btn-ghost btn-sm"
                    >
                      Remove
                    </button>
                  </div>
                </form>
              </details>
            </li>
          </ul>
          <datalist id="aibom-classifications">
            <option :for={value <- @classifications} value={value}></option>
          </datalist>
        </div>
      </div>
    </.panel>
    """
  end

  attr :row, :map, required: true
  attr :prefix, :string, required: true
  attr :label, :string, required: true
  attr :name, :string, required: true
  attr :value, :any, default: nil
  attr :evidence, :map, default: nil
  attr :list, :string, default: nil
  attr :disabled, :boolean, default: false
  slot :inner_block

  defp field_with_evidence(assigns) do
    ~H"""
    <div class="grid gap-3 sm:grid-cols-3">
      <.input
        id={"aibom-#{@prefix}-#{dom(@row.id)}"}
        name={"supplier[#{@name}]"}
        label={@label}
        value={@value}
        list={@list}
        disabled={@disabled}
      />
      {render_slot(@inner_block)}
      <.evidence_inputs row={@row} prefix={@prefix} evidence={@evidence} disabled={@disabled} />
    </div>
    """
  end

  attr :row, :map, required: true
  attr :prefix, :string, required: true
  attr :evidence, :map, default: nil
  attr :disabled, :boolean, default: false

  defp evidence_inputs(assigns) do
    ~H"""
    <.input
      id={"aibom-#{@prefix}-ref-#{dom(@row.id)}"}
      name={"supplier[#{@prefix}_ref]"}
      label="Evidence (https URL or document id)"
      value={@evidence && @evidence["ref"]}
      disabled={@disabled}
    />
    <.input
      id={"aibom-#{@prefix}-as-of-#{dom(@row.id)}"}
      name={"supplier[#{@prefix}_as_of]"}
      type="date"
      label="Evidence date"
      value={@evidence && @evidence["as_of"]}
      disabled={@disabled}
    />
    """
  end

  defp row_summary(entry) when map_size(entry) == 0, do: "Nothing declared"

  defp row_summary(entry) do
    [
      get_in(entry, ["region", "value"]),
      get_in(entry, ["training_use", "value"]) &&
        String.replace(entry["training_use"]["value"], "_", " "),
      get_in(entry, ["classification", "value"]),
      get_in(entry, ["terms", "name"])
    ]
    |> Enum.filter(&is_binary/1)
    |> case do
      [] -> "Declared"
      parts -> Enum.join(parts, " · ")
    end
  end

  @doc "The words for a sharing marking."
  @spec tlp_label(String.t()) :: String.t()
  def tlp_label("AMBER_AND_STRICT"), do: "TLP:AMBER+STRICT"
  def tlp_label(tlp), do: "TLP:" <> tlp

  defp dom(id), do: id |> :erlang.phash2() |> Integer.to_string()
end
