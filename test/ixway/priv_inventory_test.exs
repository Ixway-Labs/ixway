defmodule Ixway.PrivInventoryTest do
  @moduledoc """
  Everything under `priv/` ships: `mix release` copies it into the OTP release
  and the image build copies it whole. This keeps that set to reviewed runtime
  inputs, so test data, evaluation sets and evidence derived from internal
  observations cannot reach a public artifact by being placed here.

  `priv/static/` is governed separately by the `.dockerignore` allowlist and
  the asset build; `priv/plts/` is local Dialyzer output, excluded from the
  image build context.

  A failure here means a new file needs a decision: add its pattern below if
  the running application needs it, otherwise keep it under `test/`, `bench/`
  or `docs/`.
  """
  use ExUnit.Case, async: true

  @governed_elsewhere ["priv/static/", "priv/plts/"]

  @reviewed [
    # Runtime configuration, migrations and translations.
    "priv/runtime.exs",
    "priv/repo/seeds.exs",
    "priv/repo/migrations/.formatter.exs",
    "priv/repo/migrations/*.exs",
    "priv/gettext/*.pot",
    "priv/gettext/*/LC_MESSAGES/*.po",
    # Codex sign-in helper.
    "priv/codex-login.sh",
    # Published API contracts and shared-runtime schemas.
    "priv/contracts/management-v1.json",
    "priv/contracts/inference-device-v1.json",
    "priv/shared_runtime/*.sql",
    # Routing classifier card and judge prompts.
    "priv/routing/classifier/card.md",
    "priv/routing/classifier/prompt.md",
    "priv/routing/escalation/prompt.md",
    # Efficiency catalog. The study path is a withheld-evidence placeholder
    # the byte-pinned definitions cite.
    "priv/efficiency/type-definition.v1.schema.json",
    "priv/efficiency/candidate-study-2026-10-12.md",
    "priv/efficiency/v*/*.json",
    # Authored, fictional observed-work demo world.
    "priv/demo/observed/*.json",
    "priv/demo/observed/runtime.Dockerfile",
    "priv/demo/observed/harbor/**"
  ]

  test "every shipped priv file is a reviewed runtime input" do
    allowed = @reviewed |> Enum.flat_map(&Path.wildcard(&1, match_dot: true)) |> MapSet.new()

    unreviewed =
      "priv/**"
      |> Path.wildcard(match_dot: true)
      |> Enum.filter(&File.regular?/1)
      |> Enum.reject(
        &(String.starts_with?(&1, @governed_elsewhere) or MapSet.member?(allowed, &1))
      )

    assert unreviewed == [],
           "unreviewed files under priv/ would ship in the release:\n" <>
             Enum.map_join(unreviewed, "\n", &("  " <> &1))
  end
end
