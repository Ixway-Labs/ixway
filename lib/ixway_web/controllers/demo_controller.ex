defmodule IxwayWeb.DemoController do
  @moduledoc "Read-only showcase for an explicitly prepared fictional dataset."

  use IxwayWeb, :controller
  import Ecto.Query
  alias Ixway.{Access, Repo}
  alias Ixway.Demo.{Catalog, IllustrativeSpend}
  alias Ixway.Execution.Project
  alias Ixway.Observe.RequestRecord

  @doc "Displays the prepared showcase and limits illustrative spend to authorized readers."
  @spec show(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def show(conn, _params) do
    case Application.get_env(:ixway, :demo_runtime) do
      %{read_only: true, context: context} when is_map(context) ->
        scope = conn.assigns.current_scope
        project = Project.default_id()

        finance? =
          Access.read_population(scope) == :org and
            Access.allowed?(scope, :aggregate_read, project)

        report =
          if finance? do
            rows =
              Repo.all(
                from r in RequestRecord,
                  where: r.project_id == ^project,
                  select: %{
                    id: r.id,
                    resolved_model: r.resolved_model,
                    usage: r.usage,
                    unpriced: r.unpriced
                  }
              )

            IllustrativeSpend.compute(rows)
          end

        render(conn, :show,
          page_title: "Fictional demo provenance",
          context: context,
          catalog_version: Catalog.version(),
          report: report
        )

      _ ->
        send_resp(conn, 404, "Not found")
    end
  end
end
