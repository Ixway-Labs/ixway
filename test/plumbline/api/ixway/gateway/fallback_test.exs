defmodule Plumbline.Api.Ixway.Gateway.FallbackTest do
  use Plumbline.APICase, async: true

  public_api Ixway.Gateway.Fallback do
    @spec inspect_refusal?(
            decision :: map(),
            key :: map(),
            current_target :: map(),
            usage_permit :: map() | nil
          ) :: boolean()
    @spec policy(decision :: map()) :: map()
    @spec primary_candidates(decision :: map()) :: [map()]
    @spec primary_targets(intent :: map()) :: [map()]
    @spec target(decision :: map(), trigger :: atom(), attempts :: [map()]) :: map() | nil
    @spec validate!(intent :: map()) :: map()
  end
end
