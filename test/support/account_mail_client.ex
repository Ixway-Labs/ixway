defmodule Ixway.AccountMailClient do
  @moduledoc false
  @behaviour Swoosh.ApiClient
  @impl true
  def post(_url, _headers, _body, email) do
    {pid, status} = Application.fetch_env!(:ixway, __MODULE__)
    send(pid, {:probe_mail, email})

    {:ok, status, [],
     if(status == 200, do: ~s({"id":"test"}), else: ~s({"detail":"private-provider-error"}))}
  end
end
