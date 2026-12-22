defmodule Ixway.Admin.Operations.SettingDocumentTest do
  @moduledoc """
  `setting.document`: which structured settings a plan may replace, the
  setting's own validation, and the checked, fenced write.
  """
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Access
  alias Ixway.Accounts.Scope
  alias Ixway.Admin.Operations.{SettingChange, SettingDocument}
  alias Ixway.Operator.SettingChange, as: ChangeRow
  alias Ixway.Operator.{Settings, SettingsCache}

  @key "classify.phrases"

  setup do
    cached = :ets.lookup(SettingsCache.table(), @key)

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), @key)
      Enum.each(cached, &:ets.insert(SettingsCache.table(), &1))
    end)

    operator = user_fixture(%{role: "operator"})
    %{scope: Scope.for_user(operator), token_scope: Access.scope(%{id: operator.id})}
  end

  test "covers the document settings, less judges, provider retention and model pins" do
    keys = SettingDocument.keys()
    assert @key in keys
    assert "routing.dispatch" in keys
    assert "extract.decisions" in keys

    for key <- ~w(routing.system_one.profiles routing.native_batches intel.model_revision
                  gateway.topology pricing.tariffs),
        do: refute(key in keys)

    assert {:error, message} =
             SettingDocument.cast(%{"key" => "routing.system_one.profiles", "value" => %{}})

    assert message =~ "judge.put"
    assert {:error, _} = SettingDocument.cast(%{"key" => "gateway.topology", "value" => %{}})
    assert {:error, message} = SettingDocument.cast(%{"key" => "query.row_cap", "value" => [1]})
    assert message =~ "setting.change"
    assert {:error, _} = SettingDocument.cast(%{"key" => @key, "value" => "text"})

    assert SettingChange.refusal(@key) =~ "setting.document"
  end

  test "describes, applies once with source mcp, and refuses a stale fence", %{
    scope: scope,
    token_scope: token_scope
  } do
    value = %{"w8_class" => ["first phrase", "second phrase"]}
    assert {:ok, params} = SettingDocument.cast(%{"key" => @key, "value" => value})
    assert SettingDocument.permitted?(token_scope, params)

    assert {:ok, description} = SettingDocument.describe(token_scope, params)
    assert description.label == "Replace structured setting"
    assert Enum.join(description.consequences, " ") =~ "w8_class"
    assert description.fence == Settings.revision(@key)

    assert {:error, message} = SettingDocument.apply(token_scope, params, description.fence)
    assert message =~ "does not allow"
    assert {:ok, %{summary: summary}} = SettingDocument.apply(scope, params, description.fence)
    assert summary =~ @key
    assert Settings.value!(@key) == value
    assert Repo.get_by(ChangeRow, setting_key: @key, source: "mcp")

    assert {:error, message} = SettingDocument.apply(scope, params, description.fence)
    assert message =~ "changed after this plan was made"
    assert {:error, _} = SettingDocument.describe(token_scope, params)
  end

  test "a role without the area may not plan it" do
    finance = user_fixture(%{role: "finance"})
    refute SettingDocument.permitted?(Access.scope(%{id: finance.id}), %{"key" => @key})
  end
end
