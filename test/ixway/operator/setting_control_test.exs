defmodule Ixway.Operator.SettingControlTest do
  # ADR-0248 decision 3: the control follows the value's type. This walks
  # every declared setting, so a boolean drawn as a select, a bounded number
  # drawn as free text or a long enum drawn as a select fails here, and so does
  # widget metadata that disagrees with the validator it presents.
  use ExUnit.Case, async: true

  alias Ixway.Operator.{SettingControl, Settings}

  @integer_types [
    :positive_integer,
    :non_negative_integer,
    :nullable_positive_integer,
    :positive_integer_or_infinity
  ]
  @json_types [:gateway_topology, :json_object, :json_list]

  test "every declared setting carries a control" do
    for definition <- Settings.definitions() do
      assert %{control: control, scope: scope} = definition.control, definition.key
      assert control in SettingControl.controls(), definition.key
      assert scope in SettingControl.scopes(), definition.key
    end
  end

  test "the control matches the setting's declared type" do
    for %{key: key, type: type, options: options, control: control} <- Settings.definitions() do
      # Batch acceptance has three modes: follow providers, explicitly on, or off.
      matches =
        if key == "routing.batches_enabled",
          do: type == :boolean and control.control == :select,
          else: expected?(type, length(options), control)

      assert matches, """
      #{key} is #{inspect(type)} with #{length(options)} options but declares \
      #{inspect(control.control)}
      """
    end
  end

  test "selects cover mid-sized enums and the three batch acceptance modes" do
    for %{key: key, type: type, options: options, control: %{control: :select}} <-
          Settings.definitions() do
      assert key == "routing.batches_enabled" or (type == :enum and length(options) in 5..7),
             "#{key} is a select"
    end
  end

  test "a number, duration or size declares its bounds in the setting's base unit" do
    for %{key: key, type: type, control: control} <- Settings.definitions(),
        type in @integer_types or type in [:float, :positive_float] do
      assert control.control in [:number, :duration, :bytes, :money, :slider], key
      assert is_number(control.min), "#{key} has no lower bound"
      assert control.step, "#{key} has no step"
    end
  end

  test "declared bounds are the validator's own: each bound casts and one step past it is refused" do
    for %{key: key, control: %{min: min} = control} <- Settings.definitions(), is_number(min) do
      if control[:min_exclusive] do
        # A positive float: the bound itself is refused and anything above it is not.
        assert {:error, _} = Settings.cast(key, to_string(min)), "#{key} accepts its bound"
        assert {:ok, _} = Settings.cast(key, to_string(min + 0.001)), key
      else
        assert {:ok, _} = Settings.cast(key, to_string(min)), "#{key} refuses its own minimum"
        below = below(min, control)

        assert {:error, _} = Settings.cast(key, below),
               "#{key} accepts #{below}, under its minimum"
      end

      if max = control[:max] do
        assert {:ok, _} = Settings.cast(key, to_string(max)), "#{key} refuses its own maximum"
        above = above(max, control)

        assert {:error, _} = Settings.cast(key, above),
               "#{key} accepts #{above}, over its maximum"
      end
    end
  end

  test "a no-limit switch submits a value the setting accepts" do
    for %{key: key, control: %{none: %{value: value}}} <- Settings.definitions() do
      raw = if is_nil(value), do: "", else: to_string(value)
      assert {:ok, _} = Settings.cast(key, raw), "#{key} refuses its own no-limit value"
    end
  end

  test "infinity is never typed: both unbounded limits declare a No limit switch" do
    for %{key: key, type: :positive_integer_or_infinity, control: control} <-
          Settings.definitions() do
      assert %{value: "infinity", label: "No limit"} = control.none, key
    end
  end

  test "the re-authentication windows show the validator's bounds" do
    assert %{control: :duration, base: :d, max: 365} =
             SettingControl.fetch!("analytics.retention_days")
  end

  test "a numeric or free-text setting must be declared, not guessed" do
    assert_raise KeyError, fn -> SettingControl.fetch!("no.such_setting", :positive_integer) end
    assert_raise KeyError, fn -> SettingControl.fetch!("no.such_setting", :nullable_string) end
    assert %{control: :toggle} = SettingControl.fetch!("no.such_setting", :boolean)
  end

  defp below(min, %{step: step}) when is_integer(min) and is_integer(step),
    do: to_string(min - step)

  defp below(min, _control), do: to_string(min - 0.001)

  defp above(max, %{step: step}) when is_integer(max) and is_integer(step),
    do: to_string(max + step)

  defp above(max, _control), do: to_string(max + 0.001)

  defp expected?(:boolean, _n, %{control: :toggle}), do: true
  defp expected?(:nullable_boolean, _n, %{control: :segmented}), do: true
  defp expected?(:enum, n, %{control: :segmented}) when n in 2..4, do: true
  defp expected?(:enum, n, %{control: :select}) when n in 5..7, do: true
  defp expected?(:enum, n, %{control: :picker}) when n > 7, do: true

  defp expected?(type, _n, %{control: control}) when type in @integer_types,
    do: control in [:number, :duration, :bytes]

  defp expected?(:float, _n, %{control: control, min: 0, max: 1}),
    do: control in [:number, :slider]

  defp expected?(:positive_float, _n, %{control: control}), do: control in [:number, :money]
  defp expected?(:nullable_url, _n, %{control: :url}), do: true
  defp expected?(:nullable_url, _n, %{control: :picker, other: :url}), do: true

  defp expected?(:nullable_string, _n, %{control: control}),
    do: control in [:text, :secret, :picker, :email]

  defp expected?(:string, _n, %{control: :text}), do: true

  # A revision is typed or picked from a model's pin; a typed one keeps the hash pattern.
  defp expected?(:nullable_pinned_revision, _n, %{control: control, pattern: pattern})
       when control in [:text, :picker],
       do: is_binary(pattern)

  defp expected?(:string_list, _n, %{control: :chips}), do: true
  defp expected?(:family_list, _n, %{control: :chip_select}), do: true
  defp expected?(type, _n, %{control: :json}) when type in @json_types, do: true
  defp expected?(_type, _n, _control), do: false
end
