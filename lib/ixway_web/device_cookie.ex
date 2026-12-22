defmodule IxwayWeb.DeviceCookie do
  @moduledoc """
  A signed "known device" cookie set after a successful sign-in.

  It names the account and a random device id and is used for exactly one
  purpose: choosing which authentication budget a password attempt or
  sign-in-link request is charged to (`Ixway.Accounts.AuthAttempts`). A
  request carrying a valid claim for the account is budgeted per device, so a
  stranger exhausting the anonymous per-account budget cannot lock the owner
  out of their usual browser. The claim never authenticates, authorizes or
  skips a check: a request with a missing, forged or other-account claim is
  simply budgeted as anonymous.

  The cookie is signed with the endpoint secret, HttpOnly, SameSite=Lax and
  Secure over HTTPS. The browser pipeline mirrors a valid claim into the
  session so LiveViews, which cannot read arbitrary cookies, can use it.
  """
  import Plug.Conn

  @cookie "_ixway_web_device"
  @session_key "device_claim"
  @max_age 400 * 24 * 60 * 60

  @type claim :: {user_id :: String.t(), device_id :: String.t()}

  @doc "Preserves options for the signed device cookie plug."
  @spec init(opts :: keyword()) :: keyword()
  def init(opts), do: opts

  @doc "Mirrors the signed device claim into the session and clears a claim that is no longer valid."
  @spec call(conn :: Plug.Conn.t(), opts :: keyword()) :: Plug.Conn.t()
  def call(conn, _opts) do
    wanted = conn |> claim() |> encode()

    cond do
      get_session(conn, @session_key) == wanted -> conn
      is_nil(wanted) -> delete_session(conn, @session_key)
      true -> put_session(conn, @session_key, wanted)
    end
  end

  @doc "The verified claim carried by the request's cookie, if any."
  @spec claim(Plug.Conn.t()) :: claim() | nil
  def claim(%Plug.Conn{secret_key_base: nil}), do: nil

  def claim(conn) do
    conn = fetch_cookies(conn, signed: [@cookie])
    parse(conn.cookies[@cookie])
  end

  @doc "The claim mirrored into the session (for LiveView mounts)."
  @spec from_session(map()) :: claim() | nil
  def from_session(session) when is_map(session), do: parse(session[@session_key])

  @doc "Remembers this browser for `user_id`, keeping its device id when it is already known."
  @spec put(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  # Internal callers (demo setup) drive sign-in with a conn that has no
  # endpoint secret; there is no browser to remember, so there is no cookie.
  def put(%Plug.Conn{secret_key_base: nil} = conn, _user_id), do: conn

  def put(conn, user_id) when is_binary(user_id) do
    device_id =
      case claim(conn) do
        {^user_id, id} -> id
        _ -> :crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false)
      end

    conn
    |> put_resp_cookie(@cookie, encode({user_id, device_id}),
      sign: true,
      http_only: true,
      secure: conn.scheme == :https,
      same_site: "Lax",
      max_age: @max_age
    )
    |> put_session(@session_key, encode({user_id, device_id}))
  end

  defp encode({user_id, device_id}), do: user_id <> ":" <> device_id
  defp encode(nil), do: nil

  defp parse(value) when is_binary(value) and byte_size(value) < 128 do
    with [user_id, device_id] <- String.split(value, ":"),
         {:ok, user_id} <- Ecto.UUID.cast(user_id),
         true <- byte_size(device_id) == 22 and String.match?(device_id, ~r/\A[A-Za-z0-9_-]+\z/) do
      {user_id, device_id}
    else
      _ -> nil
    end
  end

  defp parse(_), do: nil
end
