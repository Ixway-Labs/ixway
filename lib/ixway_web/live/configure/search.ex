defmodule IxwayWeb.Configure.Search do
  @moduledoc """
  Settings and anchor destinations for the global command palette.
  """

  alias Ixway.Operator.{SettingPresentation, Settings}
  alias IxwayWeb.Configure
  alias IxwayWeb.Configure.SettingRow

  @doc "The declared settings whose words contain every word of the query."
  @spec settings(query :: String.t()) :: [map()]
  def settings(""), do: []

  def settings(query) do
    words = query |> String.downcase() |> String.split()

    # A setting a managed installation hides is not found either (ADR-0252).
    Enum.filter(Settings.definitions(), fn setting ->
      Ixway.ManagedPolicy.visible?(setting.key) and matches?(setting, words)
    end)
  end

  defp matches?(setting, words) do
    text =
      String.downcase(
        Enum.join(
          [
            setting.label,
            setting.description,
            setting.key,
            setting.group_label,
            setting.env || "",
            setting.search_terms
          ],
          " "
        )
      )

    Enum.all?(words, &String.contains?(text, &1))
  end

  @doc """
  Where an anchor lives when the section on screen does not render it. The
  navigation hook redirects there, so a link from another page that names
  the wrong section — or an anchor that was renamed — still lands on the
  control rather than on the top of an unrelated section.
  """
  @spec locations(backends :: list()) :: %{String.t() => String.t()}
  def locations(backends \\ []) do
    visible = Enum.filter(Settings.definitions(), &Ixway.ManagedPolicy.visible?(&1.key))

    settings =
      Map.new(visible, &{"setting-#{SettingRow.dom_key(&1.key)}", destination(&1)})

    shaping =
      Map.new(
        ~w(settings-shaping shaping-state shaping-toggle shaping-locked retrieval-state retrieval-toggle retrieval-locked shaping-families),
        fn id -> {id, Configure.tab_path("optimization", "shaping") <> "#" <> id} end
      )

    groups =
      visible
      |> Enum.uniq_by(& &1.group)
      |> Map.new(
        &{"settings-group-#{&1.group}",
         Configure.setting_path(&1) <> "#settings-group-#{&1.group}"}
      )

    provider_anchors =
      Enum.map(backends, &{"connection-#{&1.id}", Configure.provider_tab(&1)}) ++
        [
          {"subscription-pool-management", "pools"},
          {"individual-subscription-allowances", "subscriptions"},
          {"subscription-ownership", "subscriptions"},
          {"subscription-pools", "subscriptions"},
          {"topology-catalogue-status", "cloud"},
          {"backend-management", "cloud"}
        ]

    settings
    |> Map.merge(
      Map.new(provider_anchors, fn {id, tab} ->
        {id,
         Configure.tab_path("providers", tab) <> "#" <> URI.encode(id, &URI.char_unreserved?/1)}
      end)
    )
    |> Map.merge(groups)
    |> Map.merge(shaping)
    |> Map.merge(%{
      "labeling-key" => Configure.tab_path("intelligence", "labeling") <> "#labeling-key",
      "managed-subscriptions" =>
        Configure.tab_path("providers", "subscriptions", new: "chatgpt") <>
          "#managed-subscriptions",
      "pricing-overrides" => Configure.tab_path("pricing", "prices") <> "#pricing-overrides",
      "pricing-baseline" => Configure.tab_path("pricing", "baseline") <> "#pricing-baseline",
      # The Baseline tab's former anchor, which other pages linked to.
      "baseline-details" => Configure.tab_path("pricing", "baseline") <> "#pricing-baseline",
      "savings-baseline" => Configure.tab_path("pricing", "baseline") <> "#pricing-baseline",
      "people-directory" => Configure.tab_path("organization", "units") <> "#people-directory",
      # The claim form, the add-person form and Move someone are gone; their
      # anchors open what replaced them.
      "identity-form" =>
        Configure.tab_path("organization", "unassigned") <> "#org-unassigned-panel",
      "unclaimed" => Configure.tab_path("organization", "unassigned") <> "#org-unassigned-panel",
      "org-units" => Configure.tab_path("organization", "units") <> "#org-units-panel",
      "org-principals" => Configure.tab_path("organization", "people") <> "#org-people-panel",
      "principal-form" => Configure.tab_path("organization", "people") <> "#org-people-panel",
      "membership-form" => Configure.tab_path("organization", "people") <> "#org-people-panel",
      "operator-secrets" => Configure.tab_path("access", "secrets") <> "#operator-secrets",
      "mint-key-form" => Configure.tab_path("access", "credentials") <> "#mint-key-form",
      "minted-token" => Configure.tab_path("access", "credentials") <> "#minted-token",
      # Moved from Routing policy to Advanced with the gateway-wide settings.
      "routing-policy-overrides" =>
        Configure.tab_path("routing", "advanced") <> "#routing-policy-overrides",
      "routing-settings" => Configure.tab_path("routing", "advanced") <> "#routing-settings",
      "routing-readiness" => Configure.tab_path("routing", "advanced") <> "#routing-readiness",
      "economic-intent-status" =>
        Configure.tab_path("routing", "advanced") <> "#economic-intent-status",
      "operation-card-probe_capabilities" =>
        Configure.tab_path("instance", "operations") <> "#operation-card-probe_capabilities"
    })
  end

  @doc "The address of a setting's row."
  @spec destination(setting :: map() | String.t()) :: String.t()
  def destination(key) when is_binary(key) do
    key |> SettingPresentation.area() |> Map.put(:key, key) |> destination()
  end

  def destination(setting) do
    anchor =
      case setting.key do
        "intelligence.connections" ->
          "intelligence-connections"

        key when key in ~w(shaping.enabled shaping.families shaping.retrieval) ->
          "settings-shaping"

        key ->
          "setting-#{SettingRow.dom_key(key)}"
      end

    Configure.setting_path(setting) <> "#" <> anchor
  end
end
