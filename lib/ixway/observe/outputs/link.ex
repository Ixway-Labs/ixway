defmodule Ixway.Observe.Outputs.Link do
  @moduledoc """
  Points the label's view at the durable entity: `work_products.output_id`
  (ADR-0067).

  The labeler runs after accretion has already minted a turn's outputs, so
  linking is a pure function of what both tables hold for one turn and
  never a backend call. `link_turn/1` runs at the end of every label and
  `relink/0` runs it over history — `mix ixway.extract --relink-outputs` —
  so turns labeled before output linking existed are linked without re-labeling anything
  (ADR-0035's posture: history is reported and swept as a class, never
  re-derived to catch up).

  ## What links to what

  A turn is its *position* — the boundary message's `(agent_id, seq)` — as
  `Ixway.Observe.Outputs.Audit` compares it, because the accretion tree can
  hold two byte-identical copies of one boundary with the label anchored to
  one and the outputs re-pointed to the other. Within that position:

  * a `commit` product links to the commit output whose sha matches its
    `refs.sha` (either may be the shorter form); a command-only product
    links through its producing call, or to the position's one commit
    output when there is exactly one;
  * a `pull_request` product links to the output whose URL is its
    `refs.url`, else to the position's one opened pull request;
  * a `code_change` or `config_change` product links only when it names
    exactly one path, to the file output that path ends in (or equals,
    once its home prefix is scrubbed) — an aggregate over several files
    is several outputs, and one foreign key cannot say so, so it stays
    unlinked rather than pointing at one of them;
  * a `document` product links to the file output the labeler nominated in
    `refs.path`, else — the backfill's deterministic stand-in — to the
    position's one written file with a prose extension.

  Nothing here mints a locator: a product with no matching output stays
  unlinked, whatever the model said.

  ## Titles

  A `confirmed` product carries the title the model gave a detector
  candidate. When Tier 2 is on (`outputs.free_text`) and the linked output
  has no title of its own — a `-q` commit whose result carried no subject —
  that title is written onto the output, with `evidence.title_source`
  saying it came from the labeler. A title the parsers read from the
  producer's own result is never overwritten.
  """

  import Ecto.Query

  alias Ixway.Observe.Extract.WorkProduct
  alias Ixway.Observe.{Message, Output, OutputAttribution, Outputs}
  alias Ixway.Observe.Outputs.Parsers
  alias Ixway.Repo

  @linkable_kinds ~w(commit pull_request code_change config_change document)
  @prose_extensions ~w(.md .markdown .txt .rst .adoc .html)

  @typedoc "What one pass did: products considered, links written, outputs titled."
  @type report :: %{
          products: non_neg_integer(),
          linked: non_neg_integer(),
          titled: non_neg_integer()
        }

  @doc "The work-product kinds that can point at an output."
  @spec linkable_kinds() :: [String.t()]
  def linkable_kinds, do: @linkable_kinds

  @doc """
  Links the work products anchored to one turn to that turn's outputs, and
  titles what the labeler titled. Idempotent: a second pass writes nothing.
  """
  @spec link_turn(turn_id :: Ecto.UUID.t()) :: report()
  def link_turn(turn_id) do
    products =
      Repo.all(
        from wp in WorkProduct,
          where: wp.turn_id == ^turn_id and wp.kind in @linkable_kinds,
          select: %{
            id: type(wp.id, Ecto.UUID),
            kind: wp.kind,
            title: wp.title,
            source: wp.source,
            tool_call_id: type(wp.tool_call_id, Ecto.UUID),
            refs: wp.refs,
            output_id: type(wp.output_id, Ecto.UUID)
          }
      )

    if products == [] do
      %{products: 0, linked: 0, titled: 0}
    else
      outputs = outputs_at(turn_id)
      free_text? = Outputs.free_text?()

      Enum.reduce(products, %{products: length(products), linked: 0, titled: 0}, fn product,
                                                                                    report ->
        link_one(report, product, choose(product, outputs), free_text?)
      end)
    end
  end

  defp link_one(report, _product, nil, _free_text?), do: report

  defp link_one(report, product, output, free_text?) do
    report
    |> Map.update!(:linked, &(&1 + write_link(product, output)))
    |> Map.update!(:titled, &(&1 + write_title(product, output, free_text?)))
  end

  @doc """
  Links every turn that carries a linkable work product — the backfill.
  No backend, no enqueue: one read and one write per turn, in one process.
  """
  @spec relink() :: report()
  def relink do
    Repo.all(
      from wp in WorkProduct,
        where: not is_nil(wp.turn_id) and wp.kind in @linkable_kinds,
        distinct: true,
        select: type(wp.turn_id, Ecto.UUID)
    )
    |> Enum.reduce(%{products: 0, linked: 0, titled: 0}, fn turn_id, acc ->
      Map.merge(acc, link_turn(turn_id), fn _key, a, b -> a + b end)
    end)
  end

  # Every output attributed at the turn's position, once per (output, role),
  # with the producing call's id so a command-only product can find its own.
  defp outputs_at(turn_id) do
    case Repo.one(from m in Message, where: m.id == ^turn_id, select: {m.agent_id, m.seq}) do
      nil ->
        []

      {agent_id, seq} ->
        boundary_ids =
          Repo.all(
            from m in Message,
              where: m.agent_id == ^agent_id and m.seq == ^seq and m.turn_boundary,
              select: m.id
          )

        Repo.all(
          from at in OutputAttribution,
            join: o in Output,
            on: o.id == at.output_id,
            where: at.turn_id in ^boundary_ids,
            order_by: [asc: o.observed_at, asc: o.inserted_at],
            select: %{
              id: type(o.id, Ecto.UUID),
              kind: o.kind,
              locator_kind: o.locator_kind,
              locator: o.locator,
              title: o.title,
              evidence: o.evidence,
              role: at.role,
              tool_call_id: type(at.tool_call_id, Ecto.UUID)
            }
        )
    end
  end

  # -- choosing ---------------------------------------------------------------

  defp choose(%{kind: "commit"} = product, outputs) do
    commits = of_kind(outputs, "commit", ~w(produced amended))

    case product.refs do
      %{"sha" => sha} when is_binary(sha) ->
        Enum.find(commits, &sha_matches?(&1.locator, sha))

      _command_only ->
        by_call(commits, product.tool_call_id) || only(commits)
    end
  end

  defp choose(%{kind: "pull_request"} = product, outputs) do
    prs = of_kind(outputs, "pull_request", ~w(opened))

    case product.refs do
      %{"url" => url} when is_binary(url) -> Enum.find(prs, &(&1.locator == url))
      _no_url -> by_call(prs, product.tool_call_id) || only(prs)
    end
  end

  defp choose(%{kind: kind} = product, outputs) when kind in ~w(code_change config_change) do
    case product.refs do
      %{"paths" => [path]} when is_binary(path) -> file_at(outputs, path)
      _several_or_none -> nil
    end
  end

  defp choose(%{kind: "document"} = product, outputs) do
    case product.refs do
      %{"path" => path} when is_binary(path) ->
        file_at(outputs, path)

      _unnominated ->
        outputs
        |> of_kind("file", ~w(produced edited))
        |> Enum.filter(&(Path.extname(&1.locator) in @prose_extensions))
        |> only()
    end
  end

  defp of_kind(outputs, kind, roles) do
    outputs
    |> Enum.filter(&(&1.kind == kind and &1.role in roles))
    |> Enum.uniq_by(& &1.id)
  end

  defp by_call(_outputs, nil), do: nil
  defp by_call(outputs, tool_call_id), do: Enum.find(outputs, &(&1.tool_call_id == tool_call_id))

  defp only([output]), do: output
  defp only(_none_or_several), do: nil

  defp sha_matches?(locator, sha),
    do: String.starts_with?(locator, sha) or String.starts_with?(sha, locator)

  # A product's path is the client's absolute one; an output's locator is
  # repo-relative when the producing request's environment named the
  # checkout, and the home-scrubbed absolute path otherwise
  # (`Parsers.normalize_path/2`). The output is the one the path ends in,
  # or the one the scrubbed path equals.
  defp file_at(outputs, path) do
    scrubbed = Parsers.scrub(path)

    outputs
    |> of_kind("file", ~w(produced edited))
    |> Enum.find(fn output ->
      output.locator_kind == "path" and
        (path == output.locator or scrubbed == output.locator or
           String.ends_with?(path, "/" <> output.locator))
    end)
  end

  # -- writing ----------------------------------------------------------------

  defp write_link(%{output_id: output_id}, %{id: output_id}), do: 0

  defp write_link(product, output) do
    Repo.update_all(from(wp in WorkProduct, where: wp.id == ^product.id),
      set: [output_id: output.id]
    )

    1
  end

  defp write_title(%{source: "confirmed", title: title}, %{title: nil} = output, true)
       when is_binary(title) do
    Repo.update_all(
      from(o in Output, where: o.id == ^output.id and is_nil(o.title)),
      set: [
        title: title,
        evidence: Map.put(output.evidence || %{}, "title_source", "labeler"),
        updated_at: DateTime.utc_now()
      ]
    )
    |> elem(0)
  end

  defp write_title(_product, _output, _free_text?), do: 0
end
