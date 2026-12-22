defmodule Ixway.Repo.Migrations.AddLocalTokenizerMethod do
  use Ecto.Migration

  # ADR-0071. `local_tokenizer` is a third tier: a split weighed by a
  # locally-run tokenizer rather than by a chars-per-token average. It is
  # deliberately *not* in `Ixway.Observe.Composition.exact_methods/0` — a
  # local vocabulary is not the provider's, so these rows must never read as
  # measured.
  #
  # The constraint is worth keeping rather than dropping: it is what caught
  # this method arriving without a decision about where it belongs.
  @old ~w(usage_exact delta_exact cache_zone_exact image_formula count_tokens estimate repeat)
  @new @old ++ ~w(local_tokenizer)

  def up, do: replace_check(@new)
  def down, do: replace_check(@old)

  defp replace_check(methods) do
    drop constraint(:token_attributions, :token_attributions_method_known)

    create constraint(:token_attributions, :token_attributions_method_known,
             check: "method IN (#{Enum.map_join(methods, ", ", &"'#{&1}'")})"
           )
  end
end
