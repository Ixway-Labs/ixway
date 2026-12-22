defmodule Plumbline.Api.Ixway.Client.ErrorTest do
  use Plumbline.APICase, async: true

  public_api Ixway.Client.Error do
    @type t() :: %{type: String.t(), message: String.t() | nil, details: map()}
    @spec from_body(body :: term()) :: t() | nil
  end
end
