defmodule IxwayWeb.AccessPolicy.Interactions do
  @moduledoc "Classifies browser interactions and names the capability for each settings command."

  @profile_draft_events ~w(profile_delete profile_change profile_move profile_order profile_task profile_branch)

  @doc "Profile and policy drafts requiring routing-area admission before review."
  @spec routing_draft?(event :: String.t()) :: boolean()
  def routing_draft?(event), do: event in @profile_draft_events or event == "policy_default"

  # Commands of one Configure area that have no per-key check behind them
  # name that area's capability. The rest stay on the operator union, which
  # only owners and operators hold.
  @settings_event_actions Map.new(
                            ~w(org_save_unit org_retire_unit org_reactivate_unit org_save_person
                               org_retire_person org_reactivate_person org_link_account
                               org_unlink_account org_link_identity org_release_identity
                               org_assign_identity org_show_adoption org_hide_adoption
                               org_import_apply),
                            &{&1, :configure_organization}
                          )
                          # Providers & Models stages model changes into its draft.
                          |> Map.merge(
                            Map.new(
                              ~w(stage_model stage_model_specs stage_model_card enable_discovered),
                              &{&1, :configure_gateway}
                            )
                          )
                          |> Map.merge(
                            Map.new(
                              ~w(intel_form intel_stage intel_remove intel_prepare_check intel_discover intel_verify stage_role_key defer_intelligence),
                              &{&1, :configure_intelligence}
                            )
                          )
                          |> Map.put("insights_enterprise_posture", :configure_privacy)
                          # Data & Privacy stages the bill of materials'
                          # declarations; Save re-checks the setting's own
                          # authority (ADR-0297).
                          |> Map.merge(
                            Map.new(
                              ~w(aibom_document aibom_supplier aibom_remove),
                              &{&1, :configure_privacy}
                            )
                          )
                          # Routing › Profiles stages a profile edit; the
                          # save re-checks the topology's own authority.
                          |> Map.merge(
                            Map.new(
                              @profile_draft_events,
                              &{&1, :configure_gateway}
                            )
                          )
                          # Routing › Routing Policy stages a level's default;
                          # the save re-checks configure_gateway and the org
                          # write's project_configure.
                          |> Map.put("policy_default", :configure_gateway)
                          |> Map.put("stage_codex_key", :credential_issue)

  @doc "The capability a command `event` on `view` needs, read events aside."
  @spec event_action(view :: module(), event :: String.t()) :: atom()
  def event_action(IxwayWeb.SettingsLive, event),
    do: Map.get(@settings_event_actions, event, :operator_manage)

  def event_action(_view, _event), do: :operator_manage

  # Only these inspected callbacks change local presentation or issue scoped
  # reads. They need page admission, not recent authentication, run outside
  # the checked-command transaction, and may run in a frozen runtime.
  # Keep the view/event pairs explicit: @read_events also contains
  # upload, authentication and cancellation flows that must stay checked.
  @read_interactions %{
    IxwayWeb.UserLive.Settings => ~w(usage_preference),
    IxwayWeb.AccessLive => ~w(audit_more audit_filter),
    IxwayWeb.ApplicationLive.Runs => ~w(filter clear),
    IxwayWeb.CacheLive => ~w(filter clear refresh),
    IxwayWeb.CompositionLive => ~w(filter clear refresh tool_detail sort paginate page_size),
    IxwayWeb.InferenceDebtLive => ~w(filter clear refresh sort),
    IxwayWeb.InsightsLive => ~w(refresh measure filter clear),
    IxwayWeb.OutputLive.Index =>
      ~w(filter clear group hide_files toggle_product paginate page_size),
    IxwayWeb.OverviewLive => ~w(filter clear refresh share trend),
    IxwayWeb.RequestLive.Index => ~w(filter clear pause paginate sort page_size),
    IxwayWeb.RoutingLive => ~w(filter clear toggle select paginate page_size inspect),
    IxwayWeb.SavingsLive => ~w(filter clear refresh),
    IxwayWeb.SessionLive.Index => ~w(filter clear sort paginate page_size),
    IxwayWeb.SessionLive.Show =>
      ~w(zoom window include_unplaced composition_bucket composition_group inspect_request toggle_disclosure density check_ins clock timezone focus_turn filter clear paginate page_size toggle_panel fit toggle_call_input
         repeated_only select_network select_mcp select_call close_call),
    # Settings › Organization's dialogs, filters and tree only change what
    # the page shows (`IxwayWeb.Configure.OrganizationArea.read_events/0`).
    IxwayWeb.SettingsLive =>
      ~w(filter_keys paginate page_size platform_usage_refresh refresh_webhook_deliveries org_cancel
         org_toggle_unit org_new_unit org_edit_unit org_unit_members org_filter_people
         org_new_person org_edit_person org_change_unit org_draft_person org_identity_form
         org_assign_open org_sort_people org_adoption_open org_import_open org_import_draft
         org_import_preview org_import_back org_import_unchanged profile_layout_reset),
    IxwayWeb.SpendLive => ~w(paginate page_size filter clear refresh),
    IxwayWeb.TrafficLive => ~w(pause filter display select page inspect_request overview search),
    IxwayWeb.QueueLive => ~w(freeze refresh more filter lookup),
    IxwayWeb.Me.JobsLive => ~w(freeze refresh more filter lookup),
    IxwayWeb.ProjectJobsLive => ~w(freeze refresh more filter lookup),
    IxwayWeb.WorkloadLive => ~w(refresh),
    IxwayWeb.TurnLive.Index => ~w(filter clear),
    IxwayWeb.WasteLive => ~w(filter clear refresh),
    IxwayWeb.MCPLive => ~w(filter clear refresh),
    IxwayWeb.SkillsLive => ~w(filter clear refresh sort metric),
    IxwayWeb.SkillLive => ~w(filter clear refresh),
    IxwayWeb.MCPServerLive => ~w(filter clear refresh),
    IxwayWeb.NetworkLive => ~w(filter clear refresh),
    IxwayWeb.NetworkTargetLive => ~w(filter clear refresh),
    IxwayWeb.AIBOMLive => ~w(filter clear refresh kind export_failed),
    IxwayWeb.WorkforceLive => ~w(filter clear refresh group zoom paginate page_size person_page)
  }

  @doc "Whether this view and event pair only changes presentation or issues scoped reads."
  @spec read_interaction?(view :: module(), event :: String.t()) :: boolean()
  def read_interaction?(view, event), do: event in Map.get(@read_interactions, view, [])

  # Draft edits that change only the page's own review draft. They keep their
  # capability check (`event_action/2`) but, like display interactions, take
  # neither the organization-wide authority lock nor an audit row: they fire
  # on every form change, and the save that persists them is checked and
  # audited itself. Under the lock, one long holder froze the profile editor.
  # `profile_branch` only opens a flow branch for editing (the editor's own
  # state, nothing staged), for the same holders.
  @staging_interactions %{
    IxwayWeb.SettingsLive =>
      ~w(profile_delete profile_change profile_move profile_order profile_task profile_branch intel_form intel_stage intel_remove intel_prepare_check aibom_document aibom_supplier aibom_remove)
  }

  @doc "Whether the event edits a local review draft whose save is checked separately."
  @spec staging_interaction?(view :: module(), event :: String.t()) :: boolean()
  def staging_interaction?(view, event), do: event in Map.get(@staging_interactions, view, [])
end
