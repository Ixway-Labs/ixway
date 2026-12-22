defmodule Mix.Tasks.Ixway.Org.Import do
  @shortdoc "Previews, or applies, an organization import from a CSV or JSON file"

  @moduledoc """
  Imports units, people and their placements from a file (ADR-0275).

      mix ixway.org.import people.csv
      mix ixway.org.import people.csv --apply
      mix ixway.org.import org.json --project 6f1c… --effective-from 2026-11-01T00:00:00Z --apply

  A dry run by default: it prints the plan (units and people to create,
  moves, account links, what is unchanged, and every row error) and changes
  nothing. `--apply` applies that plan in one transaction. A file with row
  errors is never applied.

  The format comes from the extension, `.csv` or `.json`. The CSV header is

      unit_path,unit_kind,person_name,person_kind,email_or_handle,external_ref,full_list

  and only `unit_path` is required.

  Options:

  - `--project ID` — the project's id or slug (default: the default project).
  - `--effective-from TIME` — when moves and new placements take effect, an
    ISO 8601 time with an offset, not in the future (default: now, or the
    JSON document's `effective_from`).
  - `--retire-missing` — retire active people placed in a unit the file marks
    `full_list` whom no row names. Without it they are only listed.

  The task acts as the deployment operator, like the other release tasks,
  and every write is audited as `org_import` and `directory_write`.

  Exits non-zero when the file cannot be read, has row errors, or the apply
  is refused.

  ## One Oban node, not two

  Switches Oban's queues off before booting, so it does not become a second
  node that grabs jobs.
  """

  use Mix.Task

  alias Ixway.Access
  alias Ixway.Execution.Project
  alias Ixway.Org.Import
  alias Ixway.Org.Import.{Document, Plan}
  alias Ixway.Repo

  @requirements ["app.config"]
  @switches [project: :string, apply: :boolean, effective_from: :string, retire_missing: :boolean]

  @impl Mix.Task
  def run(argv) do
    oban = Application.get_env(:ixway, Oban, [])
    Application.put_env(:ixway, Oban, Keyword.put(oban, :queues, false))
    Mix.Task.run("app.start")

    case execute(argv) do
      {:ok, text} ->
        Mix.shell().info(text)

      {:error, text} ->
        Mix.shell().error(text)
        exit({:shutdown, 1})
    end
  end

  @doc """
  Parses the arguments, previews and, with `--apply`, applies. Returns the
  text to print. Public so the suite exercises it without booting a node.
  """
  @spec execute(argv :: [String.t()]) :: {:ok, String.t()} | {:error, String.t()}
  def execute(argv) do
    {opts, args, invalid} = OptionParser.parse(argv, strict: @switches)

    with {:ok, path} <- one_path(args, invalid),
         {:ok, format} <- Document.format_for(path),
         {:ok, bytes} <- read(path),
         {:ok, document} <- Import.parse(bytes, format),
         {:ok, project} <- project(opts[:project]),
         {:ok, effective_from} <- effective_from(opts[:effective_from]),
         {:ok, plan} <- preview(project, document, effective_from, opts) do
      finish(plan, project, path, opts[:apply] == true)
    else
      {:error, reason} when is_binary(reason) -> {:error, "org import: " <> reason}
    end
  end

  defp one_path([path], []), do: {:ok, path}

  defp one_path(_args, _invalid),
    do:
      {:error,
       "usage: mix ixway.org.import FILE [--project ID] [--effective-from TIME] " <>
         "[--retire-missing] [--apply]"}

  defp read(path) do
    max = Document.max_bytes()

    case File.stat(path) do
      {:ok, %{type: :regular, size: size}} when size <= max -> read_file(path)
      {:ok, %{type: :regular}} -> {:error, "#{path} is larger than #{div(max, 1_048_576)} MB"}
      {:ok, _} -> {:error, "#{path} is not a file"}
      {:error, reason} -> {:error, "cannot read #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp read_file(path) do
    case File.read(path) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, reason} -> {:error, "cannot read #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp project(nil), do: fetch_project(Project.default_id())

  defp project(ref) do
    case Ecto.UUID.cast(ref) do
      {:ok, id} -> fetch_project(id)
      :error -> project_by_slug(ref)
    end
  end

  defp fetch_project(id) do
    case Repo.get(Project, id) do
      nil -> {:error, "no project #{id}"}
      project -> {:ok, project}
    end
  end

  defp project_by_slug(slug) do
    case Repo.get_by(Project, slug: slug) do
      nil -> {:error, "no project #{inspect(slug)}"}
      project -> {:ok, project}
    end
  end

  defp effective_from(nil), do: {:ok, nil}

  defp effective_from(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> {:ok, at}
      _ -> {:error, "--effective-from must be an ISO 8601 time with an offset"}
    end
  end

  defp preview(project, document, effective_from, opts) do
    case Import.preview(Access.deployment_operator(), project.id, document,
           effective_from: effective_from,
           retire_missing: opts[:retire_missing] == true
         ) do
      {:ok, plan} -> {:ok, plan}
      {:error, :forbidden} -> {:error, "the deployment operator may not import here"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp finish(plan, project, path, apply?) do
    report = render(plan, project, path)

    cond do
      not Plan.applicable?(plan) ->
        {:error, report <> "\nNothing applied: fix the rows above and run again."}

      not apply? ->
        {:ok, report <> "\nDry run: nothing changed. Run again with --apply to apply this plan."}

      Plan.unchanged?(plan) ->
        {:ok, report <> "\nNothing to apply."}

      true ->
        case Import.apply(Access.deployment_operator(), plan) do
          {:ok, _summary} -> {:ok, report <> "\nApplied."}
          {:error, reason} -> {:error, report <> "\nNot applied: " <> refusal(reason)}
        end
    end
  end

  defp refusal(:stale_plan),
    do: "the organization changed while planning; run again to see the new plan."

  defp refusal(:forbidden), do: "the deployment operator may not import here."

  defp refusal({:failed, entry, reason}),
    do: "#{entry.at}: #{entry.op} failed (#{inspect(reason)}); nothing was written."

  defp refusal(other), do: inspect(other)

  @sections [
    create_unit: "Create units",
    mark_full_list: "Mark roster complete",
    create_person: "Create people",
    move: "Place or move",
    link_account: "Link sign-in accounts",
    retire: "Retire"
  ]

  # The plan as text.
  @spec render(Plan.t(), project :: map(), path :: String.t()) :: String.t()
  defp render(%Plan{} = plan, project, path) do
    by_op = Enum.group_by(plan.entries, & &1.op)

    head = [
      "Organization import: #{path} into project #{project.slug} (#{project.id})",
      "Effective from #{DateTime.to_iso8601(plan.effective_from)}"
    ]

    sections =
      for {op, title} <- @sections, entries = Map.get(by_op, op, []), entries != [] do
        ["", "#{title} (#{length(entries)})" | Enum.map(entries, &("  " <> line(&1)))]
      end

    unchanged = ["", "Unchanged: #{length(Map.get(by_op, :unchanged, []))}"]
    notes = for %{op: :unchanged, note: note} = e <- plan.entries, note, do: "  " <> line(e)

    (head ++ List.flatten(sections) ++ unchanged ++ notes ++ missing(plan) ++ errors(plan))
    |> Enum.join("\n")
  end

  defp missing(%Plan{missing: []}), do: []
  defp missing(%Plan{retire_missing: true}), do: []

  defp missing(%Plan{missing: missing}) do
    [
      "",
      "Not in the file, in a unit it marks full_list (#{length(missing)}); " <>
        "--retire-missing would retire them:"
      | Enum.map(missing, &"  #{&1.name} (#{&1.path})")
    ]
  end

  defp errors(%Plan{errors: []}), do: []

  defp errors(%Plan{errors: errors}),
    do: ["", "Errors (#{length(errors)})" | Enum.map(errors, &"  #{&1.at}: #{&1.reason}")]

  defp line(%{op: :create_unit} = e) do
    extra = if e.full_list, do: ", full list", else: ""
    "#{e.at}  #{e.path} (#{e.kind}#{extra})"
  end

  defp line(%{op: :mark_full_list} = e), do: "#{e.at}  #{e.path}"

  defp line(%{op: :create_person} = e),
    do: "#{e.at}  #{e.name} (#{e.kind}#{if e.external_ref, do: ", #{e.external_ref}"})"

  defp line(%{op: :move} = e), do: "#{e.at}  #{e.name}: #{e.from || "—"} → #{e.to}"
  defp line(%{op: :link_account} = e), do: "#{e.at}  #{e.name} ↔ #{e.email}"
  defp line(%{op: :retire} = e), do: "#{e.name} (#{e.path})"
  defp line(%{op: :unchanged, subject: :unit} = e), do: "#{e.at}  #{e.path}: #{e.note}"
  defp line(%{op: :unchanged} = e), do: "#{e.at}  #{e.name}: #{e.note}"
end
