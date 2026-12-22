defmodule Ixway.Security.Bearer do
  @moduledoc """
  Parses `Authorization: Bearer` credentials presented to ixway.

  The authentication scheme is case-insensitive (RFC 9110 section 11.1), so
  `bearer K` and `BEARER K` present the same credential as `Bearer K`. Only the
  scheme is normalised; the credential bytes are returned exactly as sent.
  Exactly one space separates scheme and credential, as before.
  """
  import Bitwise

  @doc "The credential in one `Authorization` header value, or `:error`."
  @spec token(value :: term()) :: {:ok, binary()} | :error
  def token("Bearer " <> token), do: {:ok, token}

  def token(<<scheme::binary-size(6), " ", token::binary>>) do
    if bearer_scheme?(scheme), do: {:ok, token}, else: :error
  end

  def token(_value), do: :error

  @doc "Every Bearer credential among `Authorization` header values, in order."
  @spec tokens(values :: [term()]) :: [binary()]
  def tokens(values), do: for(value <- values, {:ok, token} <- [token(value)], do: token)

  @doc """
  The credential when exactly one `Authorization` header carries a Bearer
  credential and no other value is present; otherwise `nil`.
  """
  @spec single(values :: [term()]) :: binary() | nil
  def single([value]) do
    case token(value) do
      {:ok, token} -> token
      :error -> nil
    end
  end

  def single(_values), do: nil

  # ASCII case folding: `bor 0x20` maps only `B`/`b` to `b`, and so on, for
  # each letter of "bearer", so no other byte can alias the scheme.
  defp bearer_scheme?(<<a, b, c, d, e, f>>) do
    (a ||| 0x20) == ?b and (b ||| 0x20) == ?e and (c ||| 0x20) == ?a and
      (d ||| 0x20) == ?r and (e ||| 0x20) == ?e and (f ||| 0x20) == ?r
  end
end
