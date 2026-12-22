defmodule Ixway.Intel.ModelsTest do
  use ExUnit.Case, async: true

  alias Ixway.Intel.Models
  alias Ixway.Operator.Settings

  doctest Models

  test "every offered pin is a full commit hash the setting accepts" do
    for model <- Models.all() do
      assert model.revision =~ ~r/\A[0-9a-f]{40}\z/, model.repo

      assert Settings.cast("intel.model_revision", model.revision) ==
               {:ok, model.revision}
    end
  end

  test "the setting's default model is offered first" do
    {:boot, default} = Settings.declared_default("intel.model_repo")
    assert hd(Models.all()).repo == default
  end
end
