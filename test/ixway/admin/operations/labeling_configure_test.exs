defmodule Ixway.Admin.Operations.LabelingConfigureTest do
  @moduledoc """
  `labeling.configure` (ADR-0281 decisions 5 and 7): the labeling backend and
  the endpoint, gateway and secret references it reads, as one fenced change
  that names where labeling text goes. Content consents stay a person's.
  """
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Accounts.Scope
  alias Ixway.Admin.Operations.{LabelingConfigure, SettingChange, SettingGroup}
  alias Ixway.ChangeLogFixtures
  alias Ixway.Commands
  alias Ixway.EgressResolverStub
  alias Ixway.Operator.{Secrets, Settings, SettingsCache}
  alias Ixway.Operator.SettingChange, as: ChangeRow

  setup do
    keys = LabelingConfigure.keys() ++ ~w(extract.session_tier extract.ephemeral)
    cached = Enum.flat_map(keys, &:ets.lookup(SettingsCache.table(), &1))
    Enum.each(keys, &:ets.delete(SettingsCache.table(), &1))

    on_exit(fn ->
      Enum.each(keys, &:ets.delete(SettingsCache.table(), &1))
      Enum.each(cached, &:ets.insert(SettingsCache.table(), &1))
    end)

    secret = "label-w8-#{System.unique_integer([:positive])}"
    {:ok, _} = Secrets.put(%{name: secret, purpose: "provider", value: "sk-w8-synthetic-value"})
    %{secret: secret}
  end

  defp args(f, overrides \\ %{}) do
    Map.merge(
      %{
        "backend" => "openai",
        "model" => "gpt-5-nano",
        "base_url" => "https://llm.w8.example.com/v1",
        "api_key_secret" => f.secret
      },
      overrides
    )
  end

  defp params(f, overrides \\ %{}) do
    {:ok, params} = LabelingConfigure.cast(args(f, overrides))
    params
  end

  test "kind, tier, and no privacy setting among its keys" do
    assert LabelingConfigure.kind() == "labeling.configure"
    assert LabelingConfigure.tier() == 2
    assert LabelingConfigure.input_schema()["additionalProperties"] == false

    for key <- LabelingConfigure.keys(),
        do: refute(Settings.authority(key) == :configure_privacy, key)
  end

  describe "cast/1" do
    test "maps fields to their settings", f do
      assert {:ok, %{"settings" => settings}} = LabelingConfigure.cast(args(f))
      assert settings["extract.backend"] == "openai"
      assert settings["extract.base_url"] == "https://llm.w8.example.com/v1"
      assert settings["extract.api_key_secret"] == f.secret
    end

    test "refuses content consents and other privacy settings" do
      for field <- ~w(session_tier ephemeral) do
        assert {:error, message} = LabelingConfigure.cast(%{field => true})
        assert message =~ "person's decision"
      end

      assert {:error, message} = LabelingConfigure.cast(%{"include_content" => true})
      assert message =~ "Unknown field"
    end

    test "refuses a key in place of a secret name, without repeating it", f do
      for raw <- ["sk-proj-AbCdEf0123456789", "ixk_secretvalue", String.duplicate("a", 70)] do
        assert {:error, message} = LabelingConfigure.cast(args(f, %{"api_key_secret" => raw}))
        assert message =~ "request_credential_entry"
        refute message =~ raw
      end

      assert {:error, message} = LabelingConfigure.cast(%{"api_key" => "sk-live"})
      assert message =~ "never carries a key"
      assert {:error, _} = LabelingConfigure.cast(args(f, %{"model" => "sk-proj-abc"}))
    end

    test "refuses a URL carrying credentials or a query, and bad values", f do
      assert {:error, _} =
               LabelingConfigure.cast(args(f, %{"base_url" => "https://u:p@llm.example.com"}))

      assert {:error, _} =
               LabelingConfigure.cast(args(f, %{"base_url" => "https://llm.example.com?key=1"}))

      assert {:error, _} = LabelingConfigure.cast(args(f, %{"base_url" => "ftp://llm"}))
      assert {:error, message} = LabelingConfigure.cast(args(f, %{"backend" => "magic"}))
      assert message =~ "choose one of"
      assert {:error, _} = LabelingConfigure.cast(%{})
    end
  end

  test "permitted? is the labeling settings' authority, without assurance", f do
    for role <- ~w(owner operator),
        do: assert(LabelingConfigure.permitted?(unassured(role), params(f)), role)

    for role <- ~w(member finance security_admin),
        do: refute(LabelingConfigure.permitted?(unassured(role), params(f)), role)
  end

  test "setting.change still refuses the references this operation takes" do
    for key <- ~w(extract.base_url extract.gateway_url),
        do: assert(SettingChange.exclusion(key) == :egress_url, key)

    for key <-
          ~w(extract.api_key_secret extract.gateway_key_secret extract.classification_key_secret),
        do: assert(SettingChange.exclusion(key) == :secret, key)
  end

  describe "describe/2" do
    test "names the endpoint host, the credential sent there and the consents", f do
      assert {:ok, row} = LabelingConfigure.describe(unassured("operator"), params(f))
      assert row.label == "Configure labeling"
      assert row.egress == ["llm.w8.example.com"]
      assert Enum.sort(Map.keys(row.fence)) == Enum.sort(LabelingConfigure.keys())

      text = Enum.join(row.consequences, " ")
      assert text =~ "real prompt and tool-result text"
      assert text =~ "straight to llm.w8.example.com"
      assert text =~ "The key stored as #{f.secret} is sent to llm.w8.example.com"
      assert text =~ "Session summaries and labeling without stored bodies are already allowed"
      assert text =~ "labeled from bytes in memory"
      assert text =~ "Privacy-mode keys and projects are excluded"
      refute inspect(row) =~ "sk-w8-synthetic-value"
    end

    test "says when a content consent is already on, without changing it", f do
      {:ok, _} =
        Settings.put_checked(
          owner_scope(),
          "extract.ephemeral",
          false,
          Settings.revision("extract.ephemeral")
        )

      {:ok, _} =
        Settings.put_checked(
          owner_scope(),
          "extract.session_tier",
          true,
          Settings.revision("extract.session_tier")
        )

      assert {:ok, row} = LabelingConfigure.describe(unassured("operator"), params(f))
      assert Enum.join(row.consequences, " ") =~ "Session summaries is already allowed"
      refute Map.has_key?(row.fence, "extract.session_tier")
    end

    test "names withdrawn consents without turning them back on", f do
      scope = owner_scope()

      for key <- ~w(extract.session_tier extract.ephemeral) do
        assert {:ok, _} = Settings.put_checked(scope, key, false, Settings.revision(key))
      end

      assert {:ok, row} = LabelingConfigure.describe(scope, params(f))
      text = Enum.join(row.consequences, " ")
      assert text =~ "Session summaries and labeling without stored bodies stay off"
      assert text =~ "Traffic without stored bodies is not labeled"

      assert {:ok, _} =
               checked(scope, fn -> LabelingConfigure.apply(scope, params(f), row.fence) end)

      refute Settings.value!("extract.session_tier")
      refute Settings.value!("extract.ephemeral")
    end

    test "through ixway, labeling leaves by this gateway; a remote gateway is egress", f do
      assert {:ok, row} =
               LabelingConfigure.describe(
                 unassured("operator"),
                 params(%{secret: f.secret}, %{"backend" => "self"})
                 |> without(~w(extract.base_url extract.api_key_secret))
               )

      assert row.egress == []
      assert Enum.join(row.consequences, " ") =~ "through this gateway"

      assert {:ok, row} =
               LabelingConfigure.describe(
                 unassured("operator"),
                 %{
                   "settings" => %{
                     "extract.backend" => "self",
                     "extract.gateway_url" => "https://ixway.w8.example.com",
                     "extract.gateway_key_secret" => f.secret
                   }
                 }
               )

      assert row.egress == ["ixway.w8.example.com"]
      assert Enum.join(row.consequences, " ") =~ "sent to ixway.w8.example.com"
    end

    test "refuses a secret that is not stored", f do
      assert {:error, message} =
               LabelingConfigure.describe(
                 unassured("operator"),
                 params(f, %{"api_key_secret" => "no-such-label-secret"})
               )

      assert message =~ "not a stored secret"
    end

    test "refuses a setting the environment sets", f do
      System.put_env("IXWAY_EXTRACT_BASE_URL", "https://env.example.com/v1")
      on_exit(fn -> System.delete_env("IXWAY_EXTRACT_BASE_URL") end)

      assert {:error, message} = LabelingConfigure.describe(unassured("operator"), params(f))
      assert message =~ "IXWAY_EXTRACT_BASE_URL"
    end

    test "a managed installation refuses the host's labeling settings", f do
      owner = unassured("owner")
      managed()

      assert {:error, message} = LabelingConfigure.describe(owner, params(f))
      assert message =~ "managed by your host"
    end
  end

  describe "apply/3" do
    test "writes each setting with source mcp, linked to the applying plan", f do
      owner = user_fixture(%{role: "owner"})
      scope = Scope.for_user(owner)
      {:ok, %{fence: fence}} = LabelingConfigure.describe(scope, params(f))

      {plan, result} =
        ChangeLogFixtures.in_plan(owner, fn ->
          checked(scope, fn -> LabelingConfigure.apply(scope, params(f), fence) end)
        end)

      assert {:ok, %{summary: summary}} = result
      refute summary =~ "sk-w8-synthetic-value"
      assert Settings.value!("extract.backend") == "openai"
      assert Settings.value!("extract.base_url") == "https://llm.w8.example.com/v1"
      assert Settings.value!("extract.session_tier")
      assert Settings.value!("extract.ephemeral")

      rows = Repo.all(from c in ChangeRow, where: c.plan_id == ^plan.id)
      assert length(rows) == 4
      assert Enum.all?(rows, &(&1.source == "mcp" and &1.changed_by_id == owner.id))
    end

    test "is refused without fresh assurance, and nothing changes", f do
      owner = user_fixture(%{role: "owner"})
      {:ok, %{fence: fence}} = LabelingConfigure.describe(Scope.for_user(owner), params(f))
      token_scope = %{Scope.for_user(owner) | auth_session_id: nil}

      assert {:error, message} =
               checked(token_scope, fn ->
                 LabelingConfigure.apply(token_scope, params(f), fence)
               end)

      assert message =~ "sign-in"
      refute Settings.value!("extract.base_url") == "https://llm.w8.example.com/v1"
    end

    test "is refused when a labeling setting it leaves alone moved after planning", f do
      scope = owner_scope()
      {:ok, %{fence: fence}} = LabelingConfigure.describe(scope, params(f))

      {:ok, _} =
        Settings.put_checked(scope, "extract.escalation", "self", fence["extract.escalation"])

      assert {:error, message} =
               checked(scope, fn -> LabelingConfigure.apply(scope, params(f), fence) end)

      assert message =~ "extract.escalation changed after this plan was made"
      refute Settings.value!("extract.backend") == "openai"
    end

    test "is refused on a managed installation", f do
      scope = owner_scope()
      {:ok, %{fence: fence}} = LabelingConfigure.describe(scope, params(f))
      managed()

      assert {:error, message} = LabelingConfigure.apply(scope, params(f), fence)
      assert message =~ "managed by your host"
    end
  end

  describe "the egress check on a managed installation" do
    # A managed host owns every labeling destination, so the lock refuses
    # first; this checks the egress step itself, through a customer-owned
    # stand-in key.
    test "refuses a URL that resolves to a private address, at planning and at apply" do
      managed()
      EgressResolverStub.install()
      key = "semantic_cache.enabled"
      EgressResolverStub.answer("llm.w8.example.com", [{8, 8, 8, 8}])
      assert SettingGroup.refusal(%{key => "https://llm.w8.example.com"}, [], [key]) == nil

      EgressResolverStub.answer("llm.w8.example.com", [{10, 0, 0, 8}])
      assert message = SettingGroup.refusal(%{key => "https://llm.w8.example.com"}, [], [key])
      assert message =~ "#{key} is refused"
    end
  end

  defp without(%{"settings" => settings}, keys), do: %{"settings" => Map.drop(settings, keys)}

  defp managed do
    previous = Application.get_env(:ixway, Ixway.Installation)
    Application.put_env(:ixway, Ixway.Installation, mode: :managed)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:ixway, Ixway.Installation, previous),
        else: Application.delete_env(:ixway, Ixway.Installation)
    end)
  end

  defp owner_scope, do: user_fixture(%{role: "owner"}) |> Scope.for_user()

  defp unassured(role),
    do: %{Scope.for_user(user_fixture(%{role: role})) | auth_session_id: nil}

  defp checked(scope, fun), do: Commands.run(scope, fn _ -> true end, fun, fn -> :refused end)
end
