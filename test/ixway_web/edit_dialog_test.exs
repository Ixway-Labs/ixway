defmodule IxwayWeb.EditDialogTest do
  use ExUnit.Case, async: true
  import Phoenix.Component
  alias Phoenix.LiveView.Socket

  test "component discard clears local drafts without requiring write assurance" do
    for {module, event, flag} <- [
          {IxwayWeb.ProviderManagerComponent, "cancel_provider", :editor_open},
          {IxwayWeb.SystemOneComponent, "cancel_judge", :editor_open}
        ] do
      socket = assign(%Socket{}, %{flag => true, :credential_revision => 0})
      assert {:noreply, result} = module.handle_event(event, %{}, socket)
      refute result.assigns[flag]
    end
  end
end
