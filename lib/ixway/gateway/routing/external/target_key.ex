defmodule Ixway.Gateway.Routing.External.TargetKey do
  @moduledoc """
  The one join key between an ixway candidate and a Switchyard `[targets.*]`
  entry (ADR-0082 decision 2).

  A decision response never carries a Switchyard `model` string ixway would
  recognize — it carries `target`, the TOML key the operator's `routes.toml`
  assigned. The reference `routes.toml` generator (a sibling package) assigns
  every target that same key, `slug(backend_id, model)`, so both producer and
  consumer read the join off this one pure function, never off struct
  equality: a decision that survived a round trip through JSON, or one
  constructed by a background worker instead of the request path, must still
  compare equal here even if its map shape drifted.

  An unmatched slug is a fallback, full stop — the mechanism that keeps
  ADR-0053's rule intact: External may only reorder candidates the router
  already filtered; it can never cause dispatch to a target ixway did not
  itself declare and admit.
  """

  @doc "The TOML target key for one (backend, model) pair."
  @spec slug(backend_id :: String.t(), model :: String.t()) :: String.t()
  def slug(backend_id, model) do
    (backend_id <> "__" <> model) |> String.replace(~r/[^A-Za-z0-9_-]/, "_")
  end
end
