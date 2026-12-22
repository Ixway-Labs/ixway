defmodule IxwayWeb.SaveConventionsTest do
  @moduledoc """
  ADR-0248 decision 2's ratchet: Configure saves through one review, and the
  count of other ways it writes may only fall.

  A *direct write* is a `phx-submit`, `phx-change` or `phx-click` binding in
  Configure code, or the `click` of a row menu item or an Add button
  (`Controls.row_menu/1`, `Controls.add_button/1`), whose event changes
  something stored without the review
  bar: a per-row or per-panel Save, an autosave on change, a modal's save, a
  one-click command. Each `file kind` pair is one save convention, and its
  count is how many bindings use it. The review bar's own events and events
  that only read, select, filter or close are not writes.

  A file whose count rises fails, and so does one whose count fell without
  its entry being lowered, so every editor rebuilt onto the review bar locks
  its gain in. Never raise an entry: stage the change through
  `IxwayWeb.Configure.Review` instead. The bespoke editors keep their own
  save until they are rebuilt onto the review bar, and History's Restore
  stays a deliberate one-click undo.
  """

  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)

  # Configure code: the frame, its area modules, Access, and the editors
  # and components the areas mount.
  @files [
           "lib/ixway_web/live/settings_live.ex",
           "lib/ixway_web/live/access_live.ex",
           "lib/ixway_web/live/provider_manager_component.ex",
           "lib/ixway_web/live/subscription_pools_component.ex",
           "lib/ixway_web/live/system_one_component.ex",
           "lib/ixway_web/live/system_one_campaign_component.ex",
           "lib/ixway_web/live/extraction_decisions_component.ex",
           "lib/ixway_web/components/routing_setup_components.ex",
           "lib/ixway_web/components/routing_setup_components/targets.ex",
           "lib/ixway_web/components/chatgpt_connection_components.ex"
         ] ++
           (Path.wildcard(
              Path.join(
                @root,
                "lib/ixway_web/live/{access_live,configure,provider_manager_component}/**/*.ex"
              )
            )
            |> Enum.map(&Path.relative_to(&1, @root)))

  # The review bar (`IxwayWeb.Configure.Review.events/0`): the one convention.
  @review ~w(stage_setting stage_reset unstage_setting discard_draft open_review close_review save_draft verify_review)

  # Events that store nothing: reading, selecting, filtering, paging,
  # opening, closing and validating a form before its own save.
  @reads ~w(filter_keys minted_view dismiss_token dismiss_minted codex_dismiss_minted validate_codex codex_models_all
            codex_models_none clear_codex_login cancel_codex_login change_provider edit_model_profile
            filter_models select_models clear_selection edit_provider model_page new_provider
            select_matching change_judge edit_judge key_page refresh_evidence inspect_campaign
            inspect_dataset refresh_campaigns change financial_scope edit set_mode change_profile
            edit_profile refresh_latency filter validate audit_more audit_filter audit_show audit_drop audit_clear platform_usage_refresh select refresh paginate
            refresh_webhook_deliveries page_size cancel_judge cancel_profile cancel_provider cancel_tariff new_judge open_wizard
            intel_form intel_discover
            wizard_kind wizard_change wizard_check wizard_continue wizard_back wizard_models
            wizard_enable_all wizard_disable_all wizard_show_all policy_find policy_keys_filter policy_show
            policy_keys_paginate policy_keys_page_size replay_threshold replay_try local_form_changed
            open_grant close_grant open_invite close_invite offboarding new_project
            new_project_change new_project_cancel
            org_cancel org_toggle_unit org_new_unit org_edit_unit org_unit_members org_filter_people
            org_new_person org_edit_person org_change_unit org_draft_person org_identity_form
            org_assign_open org_adoption_open org_import_open org_import_draft org_import_preview
            org_import_back org_import_unchanged
            pool_new pool_edit pool_close pool_validate pool_owner pool_members)

  # An editor's own events that stage into the review draft
  # (`Review.stage_value/4`, `Review.stage_object/2`). Save writes them.
  # Local inspection retains an inert observation reference; only checked
  # Review accepts it. It changes no topology, grant or resource authority.
  # Settings › Model Pricing's events (`PricingArea.draft_events/0`) all
  # read or stage; its overrides, tariffs, feeds, refresh and baseline save
  # only from the review bar.
  # Delete menu actions below stage object removals; only Review/Save commits them.
  @staging ~w(profile_delete delete_judge delete_tariff stage_codex_key stage_local_resource stage_local_trial stage_local_grant stage_local_close stage_local_cancel stage_local_deployment stage_model stage_model_specs stage_model_card stage_benchmark_match enable_discovered
               profile_change profile_move profile_order profile_task import_model_cards
               inspect preview_pricing stage_refresh draft_override stage_override draft_feed
               stage_feed unstage_feed edit_feed tariff_change tariff_edit tariff_mode tariff_import
               pricing_add pricing_cancel override_edit stage_tariff stage_baseline policy_default
               intel_stage intel_remove intel_prepare_check stage_role_key stage_categories retry_categories
               pool_stage pool_delete pool_owner_stage aibom_document aibom_supplier aibom_remove)

  # Today's direct writes, `"file kind" => bindings`. Lower an entry when it
  # falls.
  @baseline %{
    "lib/ixway_web/components/chatgpt_connection_components.ex click" => 1,
    # Settings › Organization: the dialogs' saves, account link and unlink,
    # identity link and unlink, and assign. The row-menu count (bare `click=`)
    # adds Retire and Reactivate on people and units, the same
    # confirm-then-act row command, offered both ways.
    "lib/ixway_web/live/configure/org_people.ex click" => 4,
    "lib/ixway_web/live/configure/org_people.ex submit" => 3,
    "lib/ixway_web/live/configure/org_unassigned.ex submit" => 1,
    # Retire and Reactivate, plus Show AI adoption's yes and Hide AI
    # adoption: the roster write is a yes asked beside the unit's real count,
    # with its row-menu inverse, rather than a field of Edit unit's form
    # (which counts once, for name, kind and parent).
    "lib/ixway_web/live/configure/org_units.ex click" => 4,
    # Apply import (ADR-0272): one immediate command that applies
    # a previewed plan in one checked transaction. A roster file is a batch
    # of creates and moves, not a setting, so it has no review-bar form; the
    # preview step is its review.
    "lib/ixway_web/live/configure/org_import.ex click" => 1,
    "lib/ixway_web/live/configure/org_units.ex submit" => 1,
    # Suspend, and revoke a grant, an invitation or a unit grant. Offboarding
    # impact only reads.
    "lib/ixway_web/live/access_live/page.ex click" => 4,
    "lib/ixway_web/live/access_live/page.ex submit" => 4,
    # Key issuance, key routing access and the vault live under Access. They
    # are forms (see `IxwayWeb.Configure.AccessCredentials`). Revoke and
    # Delete are in the rows' ⋯ menus, whose `click=` items this scan
    # does not read; they are still direct writes.
    # Revoke a key and delete a secret, the two commands in each row's ⋯ menu.
    "lib/ixway_web/live/configure/access_credentials.ex click" => 2,
    "lib/ixway_web/live/configure/access_credentials.ex submit" => 1,
    "lib/ixway_web/live/configure/access_credentials/key_dialogs.ex submit" => 2,
    "lib/ixway_web/live/configure/data_area.ex click" => 1,
    "lib/ixway_web/live/configure/instance_area.ex click" => 1,
    "lib/ixway_web/live/configure/instance_area.ex submit" => 1,
    # Models, Model specs and the model-card import stage into the review
    # bar; what is left is discovery, drain or resume, disable and delete,
    # items of the providers table's row ⋯ menu, and, below, the all-fields
    # form and the Add-provider wizard's Save.
    # Refresh benchmarks: queues a re-fetch of the enabled
    # benchmark sources. An operation like discovery, not a setting; it
    # declares no class and the suggestions it refreshes still stage here.
    "lib/ixway_web/live/configure/providers_components.ex click" => 5,
    # Remove from project on Access › Projects' members: Access's own
    # revoke_grant, the command the account dialog offers. Not a new
    # convention.
    "lib/ixway_web/live/configure/project_members.ex click" => 1,
    # Create project in Access › Projects' New project dialog: an Add dialog
    # creates at once, as every other one does; the project's envelope still
    # saves through the review bar.
    "lib/ixway_web/live/configure/project_create.ex submit" => 1,
    "lib/ixway_web/live/configure/providers_area/subscriptions.ex click" => 2,
    "lib/ixway_web/live/configure/providers_area/subscriptions.ex submit" => 2,
    "lib/ixway_web/live/configure/setting_row.ex click" => 1,
    # Setup's Load prices: the pricing_seed operation Instance ›
    # Operations runs, asked for from Setup. Not a setting, so it has no row to
    # stage. Setup's Restore is History's own button
    # (`SettingRow.restore_button/1`), counted above.
    "lib/ixway_web/live/configure/setup_area.ex click" => 1,
    "lib/ixway_web/live/provider_manager_component/page.ex submit" => 2,
    "lib/ixway_web/live/subscription_pools_component.ex click" => 1,
    "lib/ixway_web/live/subscription_pools_component.ex submit" => 1,
    "lib/ixway_web/live/system_one_campaign_component.ex click" => 5,
    "lib/ixway_web/live/system_one_campaign_component.ex submit" => 4,
    # Judges stage through the review bar; the paid compatibility
    # check and the paid offline evaluation stay explicit operations.
    "lib/ixway_web/live/system_one_component.ex click" => 1,
    "lib/ixway_web/live/system_one_component.ex submit" => 1
  }

  # Explicit operations on these pages have no authority to save instance
  # configuration. The mail/webhook tests send outbound probes. An Intelligence
  # check uses a separately reviewed key, and records its receipt and usage.
  # Maybe later updates only the current account's invitation preference.
  @non_config_clicks %{
    "lib/ixway_web/live/configure/instance_area.ex" => ~w(test_account_mail test_webhook),
    "lib/ixway_web/live/configure/intelligence_connections.ex" => ~w(intel_verify),
    "lib/ixway_web/live/configure/setup_area.ex" => ~w(defer_intelligence)
  }

  test "Configure gains no save convention outside the review bar" do
    actual =
      for file <- @files, reduce: %{} do
        acc ->
          @root
          |> Path.join(file)
          |> File.read!()
          |> configuration_writes(file)
          |> Enum.reduce(acc, fn {kind, _event}, acc ->
            Map.update(acc, "#{file} #{kind}", 1, &(&1 + 1))
          end)
      end

    errors =
      for key <- Enum.sort(Enum.uniq(Map.keys(@baseline) ++ Map.keys(actual))),
          old = Map.get(@baseline, key, 0),
          new = Map.get(actual, key, 0),
          old != new do
        if new > old,
          do:
            "#{key} went from #{old} to #{new}. Stage the change through the review bar " <>
              "(IxwayWeb.Configure.Review) instead of saving it here.",
          else: "#{key} improved from #{old} to #{new}; lower its entry (remove it at 0)."
      end

    assert errors == [],
           Enum.join(errors, "\n") <> "\n\ncurrent counts:\n" <> inspect(actual, pretty: true)
  end

  test "key and subscription forms retain only their reviewed direct commands" do
    expected = %{
      "access_credentials/key_dialogs.ex" => [{"submit", "mint"}, {"submit", "update_key"}],
      "providers_area/subscriptions.ex" => [
        {"click", "attach_codex_backend"},
        {"click", "codex_transition"},
        {"submit", "codex_policy"},
        {"submit", "import_codex"}
      ]
    }

    for {relative, commands} <- expected do
      path = "lib/ixway_web/live/configure/" <> relative
      assert path in @files
      assert Enum.sort(direct_writes(File.read!(Path.join(@root, path)))) == commands
    end
  end

  test "the generic setting rows write only through the review bar and History's Restore" do
    source = File.read!(Path.join(@root, "lib/ixway_web/live/configure/setting_row.ex"))

    assert direct_writes(source) == [{"click", "restore_setting"}]
    assert source =~ ~s(phx-change="stage_setting")
  end

  test "the scanner finds each kind of direct write and ignores reads and the review bar" do
    fixture = ~S"""
    <form phx-submit="save_thing" phx-change="validate">
    <button phx-click="delete_thing">x</button>
    <form phx-change="autosave_thing">
    <button phx-click={JS.push("archive_thing", value: %{id: 1})}>x</button>
    <form phx-change="stage_setting" phx-submit="stage_setting">
    <button phx-click="stage_local_deployment">Inspect</button>
    <button phx-click="save_draft">Save</button>
    <button phx-click={JS.push("close_review")}>x</button>
    <form phx-change={JS.push("local_form_changed", value: %{kind: "grant"})}>
    <:item label="Delete" click="purge_thing" />
    <:item label="Edit" click="edit_provider" />
    <:item label="Revoke" click="revoke_thing" values={%{id: 1}} danger />
    <:item label="Edit" click="select" values={%{id: 1}} />
    <Controls.add_button id="x-add" label="Add thing" click={JS.push("open_grant")} />
    """

    assert direct_writes(fixture) == [
             {"submit", "save_thing"},
             {"click", "delete_thing"},
             {"change", "autosave_thing"},
             {"click", "archive_thing"},
             {"click", "purge_thing"},
             {"click", "revoke_thing"}
           ]
  end

  test "the operation exclusions apply to the exact page and click binding" do
    source = ~S"""
    <button phx-click="intel_verify">Check</button>
    <form phx-submit="intel_verify"></form>
    <button phx-click="defer_intelligence">Maybe later</button>
    """

    assert configuration_writes(
             source,
             "lib/ixway_web/live/configure/intelligence_connections.ex"
           ) ==
             [{"submit", "intel_verify"}, {"click", "defer_intelligence"}]

    assert configuration_writes(source, "lib/ixway_web/live/configure/setup_area.ex") ==
             [{"click", "intel_verify"}, {"submit", "intel_verify"}]
  end

  defp configuration_writes(source, file) do
    source
    |> direct_writes()
    |> Enum.reject(fn {kind, event} ->
      kind == "click" and event in Map.get(@non_config_clicks, file, [])
    end)
  end

  # A row ⋯ menu item and an Add button bind their event as `click=`
  # (`IxwayWeb.Controls`), which renders as `phx-click`; read it as one.
  defp direct_writes(source) do
    ~r/(?:phx-(submit|change|click)|(?<![\w-])(click))=(?:"([a-z_:0-9-]+)"|\{JS\.push\("([a-z_:0-9-]+)")/
    |> Regex.scan(source)
    |> Enum.map(fn
      [_, kind, "", event] -> {kind, event}
      [_, kind, "", "", event] -> {kind, event}
      [_, "", kind, event] -> {kind, event}
      [_, "", kind, "", event] -> {kind, event}
    end)
    |> Enum.reject(fn {_kind, event} ->
      event in @review or event in @reads or event in @staging
    end)
  end
end
