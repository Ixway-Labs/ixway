defmodule Ixway.Observe.AIBOM.Declared do
  @moduledoc """
  The operator's declarations (`Ixway.Operator.AIBOMDeclarations`, ADR-0297)
  applied to an assembled bill. Every fact taken from them has the basis
  `:declared`: the operator's statement about a third party, which Ixway
  neither uses nor checks.

  ## The document

  The organization that answers for the bill and the subject system it
  describes go to `document.declarations`, with the default sharing
  marking. Without an organization the document keeps its `author`
  unknown; without a subject it lists `subject_system`. The organization is
  also Ixway's supplier (`gateway:ixway`).

  ## Backends

  Declarations are keyed by backend id and apply to the `:service`
  component of that id whether or not the backend is still configured:
  `declared_region`, `data_retention` (and `data_retention_days`),
  `training_use` (and `training_use_note`), `data_classification`,
  `declared_supplier` and `supplier_terms`. A self-hosted backend's
  declared supplier becomes its and its models' supplier. A model's
  `licence` is its per-model override in the terms, else the terms.

  A declared field that agrees with the configuration replaces its unknown.
  One that disagrees keeps both values: the declared fact is marked
  `conflict: true`, its unknown stays, and an unknown with the reason
  `declaration_conflict` names both. Two disagreements are recognised: a
  declared region other than the region the configuration states or the
  host implies, and a `bound` (the provider and endpoint recorded when the
  declaration was saved) other than the backend's now, which marks every
  field of that declaration.

  Evidence over twelve months older than `generated_at` is `stale: true`,
  still listed and still answering for its field.

  ## Applications

  Keyed by the application name requests assert: a declared supplier
  becomes the client's supplier, a declared licence its `licence`.
  """

  alias Ixway.Observe.AIBOM.Sources
  alias Ixway.Operator.AIBOMDeclarations

  @doc """
  `report` with `declarations` (`%{document: map(), suppliers: map()}`, as
  `AIBOMDeclarations.current/0` returns them) applied, as of `generated_at`.
  """
  @spec apply(report :: map(), declarations :: map(), generated_at :: DateTime.t()) :: map()
  def apply(report, %{document: document, suppliers: suppliers}, generated_at) do
    at = DateTime.to_date(generated_at)
    organization = organization(document["organization"], at)
    subject = subject(document["subject"], at)

    {components, unknowns} =
      Enum.map_reduce(report.components, report.unknowns, fn c, unknowns ->
        component(c, unknowns, %{
          suppliers: suppliers,
          applications: document["applications"] || %{},
          organization: organization,
          at: at
        })
      end)

    %{
      report
      | document:
          Map.put(report.document, :declarations, %{
            organization: organization,
            subject: subject,
            default_tlp: document["default_tlp"] || AIBOMDeclarations.default_tlp(),
            default_tlp_declared?: is_binary(document["default_tlp"])
          }),
        components: components,
        unknowns: unknowns |> document_unknowns(organization, subject) |> Enum.uniq()
    }
  end

  defp document_unknowns(unknowns, organization, subject) do
    unknowns =
      if organization,
        do: Enum.reject(unknowns, &(&1.subject == :document and &1.field == :author)),
        else: unknowns

    if subject do
      unknowns
    else
      [
        %{
          subject: :document,
          field: :subject_system,
          reason: :needs_operator_declaration,
          detail:
            "the system this bill describes is not declared, so it stands for observed traffic"
        }
        | unknowns
      ]
    end
  end

  defp organization(%{"name" => name} = org, at),
    do: declared(%{"name" => name, "url" => org["url"]} |> compact(), nil, at)

  defp organization(_none, _at), do: nil

  defp subject(%{"name" => _} = subject, at), do: declared(compact(subject), nil, at)
  defp subject(_none, _at), do: nil

  ## Components

  defp component(%{kind: :gateway} = c, unknowns, %{organization: org}) when not is_nil(org) do
    supplier = %{value: org.value["name"], basis: :declared}
    {%{c | supplier: supplier}, drop(unknowns, c.id, [:supplier])}
  end

  defp component(%{kind: :service} = c, unknowns, context) do
    case Map.get(context.suppliers, c.name) do
      %{} = entry -> service(c, entry, unknowns, context.at)
      nil -> {c, [classification_unknown(c.id) | unknowns]}
    end
  end

  defp component(%{kind: :model} = c, unknowns, context) do
    backend = get_in(c.facts, [:backend, :value])

    case Map.get(context.suppliers, backend) do
      %{} = entry -> model(c, entry, unknowns, context.at)
      nil -> {c, unknowns}
    end
  end

  defp component(
         %{kind: :client, facts: %{client_type: %{value: "application"}}} = c,
         unknowns,
         ctx
       ) do
    case Map.get(ctx.applications, c.name) do
      %{} = entry -> application(c, entry, unknowns, ctx.at)
      nil -> {c, unknowns}
    end
  end

  defp component(c, unknowns, _context), do: {c, unknowns}

  ## Backends

  defp service(c, entry, unknowns, at) do
    out_of_date = bound_conflict(c, entry)
    region = region_conflict(c, entry)

    facts =
      %{
        declared_region: field(entry["region"], & &1["value"], at),
        data_retention: field(entry["retention"], &compact(%{"summary" => &1["summary"]}), at),
        data_retention_days: field(entry["retention"], & &1["days"], at),
        training_use: field(entry["training_use"], & &1["value"], at),
        training_use_note: field(entry["training_use"], & &1["note"], at),
        data_classification: field(entry["classification"], & &1["value"], at),
        declared_supplier: field(entry["supplier"], &named/1, at),
        supplier_terms: field(entry["terms"], &named/1, at)
      }
      |> drop_nil()
      |> Map.new(fn {key, fact} ->
        conflict? = out_of_date != nil or (key == :declared_region and region != nil)
        {key, if(conflict?, do: Map.put(fact, :conflict, true), else: fact)}
      end)

    supplier = self_hosted_supplier(c, facts)

    answered =
      for {key, fields} <- [
            declared_region: [:hosting_region],
            data_retention: [:data_retention_terms],
            training_use: [:training_use_terms],
            declared_supplier: if(supplier, do: [:supplier], else: [])
          ],
          fact = facts[key],
          not Map.get(fact, :conflict, false),
          field <- fields,
          do: field

    unknowns =
      unknowns
      |> drop(c.id, answered)
      |> then(&if(facts[:data_classification], do: &1, else: [classification_unknown(c.id) | &1]))
      |> conflicts(c.id, region, out_of_date)

    {%{c | facts: Map.merge(c.facts, facts), supplier: supplier || c.supplier}, unknowns}
  end

  defp model(c, entry, unknowns, at) do
    out_of_date? = entry["bound"] != nil and bound_conflict_model(c, entry)
    terms = entry["terms"]
    override = terms && get_in(terms, ["models", c.name])
    licence = override || terms

    facts =
      %{
        licence: field(licence, &named/1, at),
        declared_supplier: field(entry["supplier"], &named/1, at)
      }
      |> drop_nil()
      |> Map.new(fn {key, fact} ->
        {key, if(out_of_date?, do: Map.put(fact, :conflict, true), else: fact)}
      end)

    supplier = if is_nil(c.supplier) and facts[:declared_supplier], do: supplier_of(facts)
    answered = if out_of_date?, do: [], else: answered_model(facts, supplier)

    {%{c | facts: Map.merge(c.facts, facts), supplier: supplier || c.supplier},
     drop(unknowns, c.id, answered)}
  end

  defp answered_model(facts, supplier) do
    if(facts[:licence], do: [:licence], else: []) ++ if(supplier, do: [:supplier], else: [])
  end

  defp application(c, entry, unknowns, at) do
    evidence = entry["evidence"]

    facts =
      %{
        declared_supplier: field(entry["supplier"], &named/1, at, evidence),
        licence: field(entry["licence"], &named/1, at, evidence)
      }
      |> drop_nil()

    supplier = if facts[:declared_supplier], do: supplier_of(facts)

    answered =
      if(supplier, do: [:supplier, :producer], else: []) ++
        if facts[:licence], do: [:licence], else: []

    {%{c | facts: Map.merge(c.facts, facts), supplier: supplier || c.supplier},
     drop(unknowns, c.id, answered)}
  end

  # A self-hosted backend names no supplier of its own; a declared one
  # stands. A hosted backend keeps its configured provider, and the
  # declaration stays a fact beside it.
  defp self_hosted_supplier(%{supplier: nil}, %{declared_supplier: %{conflict: true}}), do: nil

  defp self_hosted_supplier(%{supplier: nil}, %{declared_supplier: _} = facts),
    do: supplier_of(facts)

  defp self_hosted_supplier(_c, _facts), do: nil

  defp supplier_of(%{declared_supplier: %{value: %{"name" => name}} = fact}),
    do: %{value: name, basis: :declared, evidence: fact[:evidence]} |> drop_nil()

  ## Conflicts

  # The region the configuration states or the backend's host implies,
  # against the declared one.
  defp region_conflict(c, entry) do
    with %{"value" => declared} <- entry["region"],
         %{value: configured} when configured != declared <- c.facts[:region] do
      {declared, configured}
    else
      _agrees_or_absent -> nil
    end
  end

  # The provider and endpoint the declaration was saved against, against
  # the backend as configured now. A backend no longer configured has
  # nothing to compare.
  defp bound_conflict(c, %{"bound" => %{} = bound}) do
    case AIBOMDeclarations.bound(Sources.backend(c.name)) do
      nil -> nil
      ^bound -> nil
      now -> {bound, now}
    end
  end

  defp bound_conflict(_c, _entry), do: nil

  defp bound_conflict_model(c, entry) do
    backend = get_in(c.facts, [:backend, :value])
    bound_conflict(%{name: backend}, entry) != nil
  end

  defp conflicts(unknowns, id, region, out_of_date) do
    [
      region &&
        conflict(
          id,
          :hosting_region,
          "declared #{elem(region, 0)}; the configuration says #{elem(region, 1)}"
        ),
      out_of_date &&
        conflict(
          id,
          :supplier_declaration,
          "declared for provider #{provider(elem(out_of_date, 0))}" <>
            "; the backend is now provider #{provider(elem(out_of_date, 1))}" <>
            endpoint_changed(out_of_date) <> ", so the declaration may be out of date"
        )
    ]
    |> Enum.filter(&is_map/1)
    |> Enum.concat(unknowns)
  end

  # The endpoint itself is never named: an internal host would need
  # withholding, and that the endpoint moved is what matters.
  defp endpoint_changed({%{"endpoint" => a}, %{"endpoint" => b}}) when a != b,
    do: " at a different endpoint"

  defp endpoint_changed(_same), do: ""

  defp provider(%{"provider" => provider}) when is_binary(provider), do: provider
  defp provider(_none), do: "unknown"

  defp conflict(id, field, detail),
    do: %{subject: id, field: field, reason: :declaration_conflict, detail: detail}

  defp classification_unknown(id),
    do: %{
      subject: id,
      field: :data_classification,
      reason: :needs_operator_declaration,
      detail: "how the data sent to this backend is classified is the operator's to declare"
    }

  ## Facts

  defp field(entry, value, at, fallback_evidence \\ nil)
  defp field(nil, _value, _at, _evidence), do: nil

  defp field(entry, value, at, fallback_evidence) do
    case value.(entry) do
      nil -> nil
      v -> declared(v, entry["evidence"] || fallback_evidence, at)
    end
  end

  defp declared(value, evidence, at) do
    {evidence, stale?} =
      case evidence do
        %{} = e ->
          as_of = e["as_of"] && Date.from_iso8601!(e["as_of"])
          {%{ref: e["ref"], as_of: as_of}, AIBOMDeclarations.stale?(as_of, at)}

        nil ->
          {nil, false}
      end

    %{value: value, basis: :declared, evidence: evidence, stale: stale?}
    |> Map.reject(fn {key, v} -> is_nil(v) or (key == :stale and v == false) end)
  end

  defp named(%{"name" => name} = entry), do: compact(%{"name" => name, "url" => entry["url"]})

  defp compact(map), do: map |> Map.reject(fn {_k, v} -> is_nil(v) end) |> Map.drop(["evidence"])

  defp drop_nil(map), do: map |> Enum.reject(fn {_k, v} -> is_nil(v) end) |> Map.new()

  defp drop(unknowns, id, fields),
    do: Enum.reject(unknowns, &(&1.subject == id and &1.field in fields))
end
