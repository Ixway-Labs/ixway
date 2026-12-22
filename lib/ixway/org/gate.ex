defmodule Ixway.Org.Gate do
  @moduledoc """
  The individual-level visibility gate (ADR-0066), applied to a level of the
  org tree before it renders.

  Three settings, one struct, one pure `apply/2`:

  * `individual_level` off — no principal rows anywhere, no person page;
    the rows are folded into a single stated suppression, never dropped.
  * `min_group_size` — a unit with fewer *active* principals than the floor
    is shown only in its parent's total, as one row saying how many units
    and members were folded; and because a principal is a group of one,
    any floor above one suppresses every principal row too, so a
    two-person unit cannot be read by subtraction.
  * `individual_narratives` off — prose (session purpose and narrative,
    turn summaries, work-product and output titles) is withheld on a named
    person row, for every viewer whatever their role; the closed
    vocabularies render regardless. `prose_withheld_reason/0` is how a page
    says so.

  Suppression hides a row, never the money: a folded unit's spend still
  sits in the level's total above the table. `settings/0` resolves the three
  keys from the authoritative operator store off the request path; everything else is pure so every
  combination is a unit test, and the Workforce page and the Spend page's
  person table apply the same struct.
  """

  alias Ixway.Operator.{SettingPresentation, Settings}

  @narratives_key "insights.individual_narratives"

  @type t :: %__MODULE__{
          individual_level: boolean(),
          min_group_size: pos_integer(),
          narratives: boolean()
        }

  defstruct individual_level: true, min_group_size: 1, narratives: false

  @typedoc "Why principal rows are withheld at a level."
  @type refusal :: :individual_level_off | {:floor, pos_integer()}

  @typedoc """
  One row a level renders. `grain` says what it names; `members` is a
  unit's active principal count in the window (ignored for a principal).
  """
  @type row :: %{required(:grain) => :unit | :principal, optional(:members) => non_neg_integer()}

  @type applied :: %{
          rows: [row()],
          folded: %{units: pos_integer(), members: non_neg_integer(), floor: pos_integer()} | nil,
          suppressed: %{principals: pos_integer(), reason: refusal()} | nil
        }

  @doc "The gate as configured: environment over store over default (ADR-0032)."
  @spec settings() :: t()
  def settings do
    policy = Settings.current_values(Ixway.Org.insights_keys())

    %__MODULE__{
      individual_level: policy["insights.individual_level"],
      min_group_size: policy["insights.min_group_size"],
      narratives: policy[@narratives_key]
    }
  end

  @doc "Whether a principal may be a row or a page at all."
  @spec persons_allowed?(gate :: t()) :: boolean()
  def persons_allowed?(%__MODULE__{} = gate), do: is_nil(person_refusal(gate))

  @doc "Why a principal is not shown, or `nil` when it may be."
  @spec person_refusal(gate :: t()) :: refusal() | nil
  def person_refusal(%__MODULE__{individual_level: false}), do: :individual_level_off
  def person_refusal(%__MODULE__{min_group_size: floor}) when floor > 1, do: {:floor, floor}
  def person_refusal(%__MODULE__{}), do: nil

  @doc """
  The rows a level may render, with what was withheld stated: unit rows
  under the floor become one `folded` entry, principal rows become one
  `suppressed` entry when persons are not allowed. Order is kept.
  """
  @spec apply(gate :: t(), rows :: [row()]) :: applied()
  def apply(%__MODULE__{} = gate, rows) when is_list(rows) do
    {units, principals} = Enum.split_with(rows, &(&1.grain == :unit))
    {kept_units, folded_units} = Enum.split_with(units, &(not under_floor?(gate, &1)))

    {kept_principals, suppressed} =
      if persons_allowed?(gate), do: {principals, []}, else: {[], principals}

    kept = MapSet.new(kept_units ++ kept_principals, &{&1.grain, Map.get(&1, :id)})

    %{
      rows: Enum.filter(rows, &MapSet.member?(kept, {&1.grain, Map.get(&1, :id)})),
      folded:
        case folded_units do
          [] ->
            nil

          folded ->
            %{
              units: length(folded),
              members: folded |> Enum.map(&Map.get(&1, :members, 0)) |> Enum.sum(),
              floor: gate.min_group_size
            }
        end,
      suppressed:
        case suppressed do
          [] -> nil
          list -> %{principals: length(list), reason: person_refusal(gate)}
        end
    }
  end

  # A floor of one folds nothing: a unit with no activity yet is still a
  # unit, and the default gate must show the whole tree.
  defp under_floor?(%__MODULE__{min_group_size: 1}, _row), do: false

  defp under_floor?(%__MODULE__{min_group_size: floor}, row),
    do: Map.get(row, :members, 0) < floor

  @doc "Prose on a named person row: the text when narratives are on, else `nil`."
  @spec prose(gate :: t(), text :: String.t() | nil) :: String.t() | nil
  def prose(%__MODULE__{narratives: true}, text), do: text
  def prose(%__MODULE__{}, _text), do: nil

  @doc "Whether `prose/2` withheld text that exists: the case a page must explain."
  @spec prose_withheld?(gate :: t(), text :: String.t() | nil) :: boolean()
  def prose_withheld?(%__MODULE__{} = gate, text),
    do: is_binary(text) and is_nil(prose(gate, text))

  @doc """
  The narratives switch as the Settings page names it, with its key — the
  words every surface that withholds prose under it uses.
  """
  @spec narratives_setting() :: String.t()
  def narratives_setting do
    label = SettingPresentation.fetch!(@narratives_key).label
    "“#{label}” (#{@narratives_key})"
  end

  @doc """
  Why prose beside a named person is withheld, and who can change that.

  The switch is one organization-wide setting with no per-role override
  (ADR-0066), so an admin who reads "withheld" is not missing a capability.
  Every surface the switch governs says so in these words: the Workforce
  person view, Sessions, Outputs, Efficiency and the query planner's note.
  """
  @spec prose_withheld_reason() :: String.t()
  def prose_withheld_reason do
    "#{narratives_setting()} is off. It is an organization-wide privacy setting, " <>
      "not a permission of a role: someone who can configure privacy turns it on " <>
      "in Settings › Data & Privacy."
  end

  @doc "The literal a folded row carries."
  @spec folded_label(
          folded :: %{units: pos_integer(), members: non_neg_integer(), floor: pos_integer()}
        ) ::
          String.t()
  def folded_label(%{units: units, members: members, floor: floor}) do
    "#{units} #{plural(units, "unit")} with #{members} #{plural(members, "member")} " <>
      "below the floor of #{floor} — shown in the total above, not as rows"
  end

  @doc "The literal a suppressed-principals row carries."
  @spec suppressed_label(suppressed :: %{principals: pos_integer(), reason: refusal()}) ::
          String.t()
  def suppressed_label(%{principals: n, reason: :individual_level_off}),
    do: "#{n} #{plural(n, "person")} not shown — individual level is off"

  def suppressed_label(%{principals: n, reason: {:floor, floor}}),
    do:
      "#{n} #{plural(n, "person")} below the floor of #{floor} — shown in the total above, not as rows"

  defp plural(1, word), do: word
  defp plural(_n, "person"), do: "people"
  defp plural(_n, word), do: word <> "s"
end
