defmodule IxwayWeb.AIBOMExportController do
  @moduledoc """
  `GET /agents/bill-of-materials/export?format=cyclonedx|csv[&internal_hosts=include]&<the page's filter>`
  — the AI bill of materials over `/agents/bill-of-materials`'s own filter,
  in the authenticated browser pipeline.

    * `format=cyclonedx` — the whole bill as a CycloneDX 1.7 JSON document
      (`Ixway.Observe.AIBOM.CycloneDX`) with a fresh `urn:uuid:` serial
      number, served as `application/vnd.cyclonedx+json`.
    * `format=csv&table=components|unknowns|relationships` — one of its
      tables, from `IxwayWeb.AIBOMTables`, the rows the page draws. An
      unknown is a blank cell, never a `0`.

    * `file=cyclonedx|components|unknowns|relationships` — the same, named
      in one choice, as the page's export chooser sends it.

  Anything else in `format`, `table`, `file`, `internal_hosts` or `tlp` is a 422.

  ## Sharing marking

  `tlp=CLEAR|GREEN|AMBER|AMBER_AND_STRICT|RED` marks the file (ADR-0297).
  Absent, it is the declared `default_tlp`, else AMBER: a file never leaves
  unmarked. The CycloneDX document carries it as
  `metadata.distributionConstraints.tlp`; every file, CSV included, carries
  it in the `x-ixway-tlp` response header, as the period and filter travel,
  rather than as a line above the CSV's column header that a reader
  expecting RFC 4180 would take for data. The audit records the marking.

  A file is always the whole filtered bill: the page's `kind=` view is not
  read. The filter is the page's URL, read by the same codec and allowlist
  for this reader (`IxwayWeb.Filters.reader_dims/3`), with a project the
  reader may not query ignored as the page ignores it
  (`IxwayWeb.AIBOMLive.scope_projects/2`).

  ## Authority

  `org_aggregate?` and `export_aggregate`, as for Spend. System-prompt
  fingerprints are derived from captured content, so they are listed only
  when the reader also has organization content access (the page's rule)
  and holds `export_content` on every project in scope; otherwise the file
  counts them, as the page does for a reader without content access. Both
  are rechecked immediately before delivery, and a change in between
  refuses the file. Every outcome is audited: `export_aggregate`, plus
  `export_content` when fingerprints left; a refusal as `denied`.

  ## Internal hosts

  By default a file withholds every loopback or private host behind a
  placeholder that keeps its scope (`Ixway.Observe.AIBOM.Withhold`): a
  self-hosted backend's endpoint, an MCP server's origin, a network
  destination, and any id built from one. `internal_hosts=include` restores
  them. The page always shows them.

  The period travels with the file: its UTC dates in the filename,
  `x-ixway-period-from`/`-to`, and `x-ixway-filter` (the filter in URL form,
  with a person's value redacted as the document records it).
  """

  use IxwayWeb, :controller

  alias Ixway.{Access, Execution}
  alias Ixway.Observe.AIBOM
  alias Ixway.Observe.AIBOM.{CycloneDX, Withhold}
  alias Ixway.Operator.AIBOMDeclarations
  alias Ixway.Query.{Filter, Scope}
  alias IxwayWeb.{AccessPolicy, AIBOMLive, AIBOMTables, CSV, Filters}
  alias Plug.Conn.Query

  @formats ~w(cyclonedx csv)
  @page_params ~w(kind format table file internal_hosts tlp)

  # The person-valued fields a page filter can carry; their values never
  # leave in a header (`Ixway.Observe.AIBOM.redact/1` does the same in the file).
  @person_fields [:principal, :user]

  @doc "Exports the filtered bill of materials with the selected sharing marking."
  @spec show(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def show(conn, params) do
    caller = conn.assigns.current_scope
    {format, table} = file(params)

    cond do
      not permitted?(caller) ->
        Access.audit(caller, :export_aggregate, "aibom", :denied)
        forbidden(conn, "This export is outside your permissions.")

      Map.has_key?(params, "file") and format not in @formats ->
        unprocessable(
          conn,
          "file must be one of: " <> Enum.join(["cyclonedx" | AIBOMTables.tables()], ", ")
        )

      problem = option_problem(params) ->
        unprocessable(conn, problem)

      format not in @formats ->
        unprocessable(conn, "format must be one of: " <> Enum.join(@formats, ", "))

      format == "csv" and table not in AIBOMTables.tables() ->
        unprocessable(conn, "table must be one of: " <> Enum.join(AIBOMTables.tables(), ", "))

      true ->
        export(conn, {format, table}, params, Scope.for_caller(caller))
    end
  end

  # The chooser's options: private hosts and the sharing marking.
  defp option_problem(params) do
    cond do
      params["internal_hosts"] not in [nil, "include"] ->
        "internal_hosts must be include, or absent to withhold them"

      params["tlp"] not in [nil | AIBOMDeclarations.tlp_values()] ->
        "tlp must be one of: " <>
          Enum.join(AIBOMDeclarations.tlp_values(), ", ") <>
          ", or absent for the declared default"

      true ->
        nil
    end
  end

  # The page's export chooser names the file in one choice (`file=`); a
  # link names it as `format=` and, for a CSV, `table=`.
  defp file(%{"file" => "cyclonedx"}), do: {"cyclonedx", "components"}

  defp file(%{"file" => table}) when is_binary(table) do
    if table in AIBOMTables.tables(), do: {"csv", table}, else: {nil, nil}
  end

  defp file(%{"file" => _other}), do: {nil, nil}
  defp file(params), do: {params["format"], params["table"] || "components"}

  defp permitted?(caller),
    do: AccessPolicy.org_aggregate?(caller) and Access.authorize(caller, :export_aggregate) == :ok

  defp content?(%Scope{caller: caller, projects: projects}) do
    AccessPolicy.org_content?(caller) and projects != [] and
      Enum.all?(projects, &(Access.authorize(caller, :export_content, &1) == :ok))
  end

  defp export(conn, kind, params, scope) do
    {dims, opts} = AIBOMLive.filter_spec()
    {people?, content_dims?} = AccessPolicy.dimension_disclosure(conn.assigns.current_scope)
    dims = Filters.reader_dims(dims, people?, content_dims?)
    opts = Keyword.put(opts, :page_params, @page_params)

    slugs =
      conn.assigns.current_scope |> Execution.list_projects(:query_read) |> Enum.map(& &1.slug)

    filter = params |> Filters.parse(dims, opts) |> AIBOMLive.scope_projects(slugs)
    now = DateTime.utc_now()
    {from, to} = Filter.time_bounds(filter, now)
    content? = content?(scope)
    report = filter |> AIBOM.report(now: now, content?: content?) |> hosts(params)
    tlp = params["tlp"] || report.document.declarations.default_tlp
    report = put_in(report.document.tlp, tlp)

    if Scope.current?(scope) and permitted?(scope.caller) and content?(scope) == content? do
      audit(scope.caller, kind, content?, tlp)

      conn
      |> put_resp_header("x-ixway-tlp", tlp)
      |> put_resp_header("x-ixway-period-from", (from && DateTime.to_iso8601(from)) || "")
      |> put_resp_header("x-ixway-period-to", DateTime.to_iso8601(to || now))
      |> put_resp_header("x-ixway-filter", filter_header(filter, opts))
      |> put_resp_header("cache-control", "no-store")
      |> deliver(kind, report, {from, to || now})
    else
      forbidden(conn, "Your access changed before export delivery.")
    end
  end

  defp hosts(report, %{"internal_hosts" => "include"}), do: report
  defp hosts(report, _params), do: Withhold.hosts(report)

  # The content type and disposition are set in the same pipeline as the
  # body, where Sobelow's XSS check can see them: a download, never HTML.
  defp deliver(conn, {"cyclonedx", _table}, report, bounds) do
    body =
      report
      |> CycloneDX.encode(serial_number: "urn:uuid:" <> Ecto.UUID.generate())
      |> Jason.encode!()

    filename = CSV.export_filename("aibom", bounds, "cdx.json")

    conn
    |> put_resp_header("content-type", "application/vnd.cyclonedx+json")
    |> put_resp_header("content-disposition", ~s(attachment; filename="#{filename}"))
    |> send_resp(200, body)
  end

  defp deliver(conn, {"csv", table}, report, bounds) do
    filename = CSV.filename("aibom-" <> table, bounds)

    conn
    |> put_resp_content_type("text/csv")
    |> put_resp_header("content-disposition", ~s(attachment; filename="#{filename}"))
    |> send_resp(200, Enum.map_join(AIBOMTables.csv_rows(table, report), &CSV.line/1))
  end

  # The sharing marking the file left with is part of the record.
  defp audit(caller, {format, table}, content?, tlp) do
    resource = if format == "csv", do: "aibom:csv:" <> table, else: "aibom:cyclonedx"
    metadata = %{"tlp" => tlp}
    Access.audit(caller, :export_aggregate, resource, :allowed, metadata)
    if content?, do: Access.audit(caller, :export_content, resource, :allowed, metadata)
  end

  # The window is spelled even when it is the page's default, which the
  # page's own URL leaves out: a file read next month has no default.
  defp filter_header(filter, opts) do
    filter
    |> redact_people()
    |> Filters.encode(Keyword.delete(opts, :default_window))
    |> Query.encode()
  end

  defp redact_people(%Filter{} = filter) do
    filter
    |> Filter.clauses()
    |> Enum.reduce(%{filter | where: nil}, fn
      {field, op, values}, acc when field in @person_fields and is_list(values) ->
        Filter.put(acc, {field, op, Enum.map(values, fn _ -> "[redacted]" end)})

      {field, op, value}, acc
      when field in @person_fields and op != :exists and is_binary(value) ->
        Filter.put(acc, {field, op, "[redacted]"})

      leaf, acc ->
        Filter.put(acc, leaf)
    end)
  end

  defp forbidden(conn, message), do: conn |> put_status(403) |> text(message)
  defp unprocessable(conn, message), do: conn |> put_status(422) |> text(message)
end
