defmodule Ixway.Observe.Extract.DecisionConfigTest do
  use ExUnit.Case, async: true
  alias Ixway.Observe.Extract.DecisionConfig

  @key "8a1c2c4e-8f6d-4a37-9a0b-0c1d2e3f4a5b"
  @other "0b7e4f52-1d3c-4e8a-9f60-7a1b2c3d4e5f"

  describe "scope" do
    test "a fresh policy covers every client key" do
      assert DecisionConfig.defaults()["scope"] == "all"
      assert DecisionConfig.defaults()["enabled"] == false
    end

    test "a stored policy from before scope keeps meaning only its listed keys" do
      legacy = %{"enabled" => true, "profile" => "jev", "key_ids" => [@key], "epoch" => "live-1"}

      assert DecisionConfig.scope(legacy) == "keys"
      assert DecisionConfig.covers?(legacy, @key)
      refute DecisionConfig.covers?(legacy, @other)
    end

    test "validating a legacy policy keeps its key list rather than widening it" do
      assert {:ok, %{"scope" => "keys", "key_ids" => [@key]}} =
               DecisionConfig.validate(%{
                 "enabled" => true,
                 "profile" => "jev",
                 "key_ids" => [@key],
                 "epoch" => "1"
               })
    end

    test "all covers a key no list names; keys covers only the list" do
      all = %{"enabled" => true, "scope" => "all", "profile" => "jev", "key_ids" => [@key]}
      assert DecisionConfig.covers?(all, @other)
      refute DecisionConfig.covers?(%{all | "scope" => "keys"}, @other)
      refute DecisionConfig.covers?(all, nil)
    end
  end

  describe "validate/1" do
    test "all keys needs only a connection" do
      assert {:ok, policy} =
               DecisionConfig.validate(%{"enabled" => true, "scope" => "all", "profile" => "jev"})

      assert policy == %{
               "enabled" => true,
               "scope" => "all",
               "profile" => "jev",
               "key_ids" => [],
               "epoch" => "1"
             }

      assert {:error, sentence} =
               DecisionConfig.validate(%{"enabled" => true, "scope" => "all", "profile" => nil})

      assert sentence =~ "Choose a System One connection"
    end

    test "limited to keys needs at least one key" do
      assert {:error, sentence} =
               DecisionConfig.validate(%{
                 "enabled" => true,
                 "scope" => "keys",
                 "profile" => "jev",
                 "key_ids" => []
               })

      assert sentence =~ "at least one client key"

      assert {:ok, %{"key_ids" => [@other, @key]}} =
               DecisionConfig.validate(%{
                 "enabled" => true,
                 "scope" => "keys",
                 "profile" => "jev",
                 "key_ids" => [@key, @other, @key]
               })
    end

    test "unknown fields, unknown scopes and malformed epochs are refused" do
      assert {:error, _} = DecisionConfig.validate(%{"enabled" => false, "mode" => "trial"})
      assert {:error, _} = DecisionConfig.validate(%{"scope" => "some"})
      assert {:error, _} = DecisionConfig.validate(%{"epoch" => ""})
      assert {:error, _} = DecisionConfig.validate("on")
    end

    test "a stored epoch is still accepted" do
      assert {:ok, %{"epoch" => "live-7"}} = DecisionConfig.validate(%{"epoch" => "live-7"})
    end
  end

  describe "retry/1" do
    test "moves the epoch to its next round" do
      assert DecisionConfig.retry(%{"epoch" => "1"})["epoch"] == "2"
      assert DecisionConfig.retry(%{"epoch" => "live-9"})["epoch"] == "live-10"
      assert DecisionConfig.retry(%{"epoch" => "trial"})["epoch"] == "trial-2"
    end
  end

  describe "generation/1" do
    test "a key list or scope change keeps the generation; a connection or epoch change does not" do
      policy = %{
        "enabled" => true,
        "scope" => "keys",
        "profile" => "jev",
        "key_ids" => [@key],
        "epoch" => "1"
      }

      generation = DecisionConfig.generation(policy)
      assert DecisionConfig.generation(%{policy | "key_ids" => [@key, @other]}) == generation
      assert DecisionConfig.generation(%{policy | "scope" => "all"}) == generation
      refute DecisionConfig.generation(%{policy | "epoch" => "2"}) == generation
      refute DecisionConfig.generation(%{policy | "profile" => "other"}) == generation
    end

    test "a stored policy from before scope keeps the generation it was classified under" do
      legacy = %{"enabled" => true, "profile" => "jev", "key_ids" => [@key], "epoch" => "1"}
      assert DecisionConfig.generation(legacy) == legacy
    end
  end
end
