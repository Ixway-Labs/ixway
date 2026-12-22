defmodule Ixway.Audit.Check do
  @moduledoc "A stable audit identity and its scope, resource description, and check callback."

  @enforce_keys [:id, :name, :scope, :resource, :run]
  defstruct [:id, :name, :scope, :resource, :run]

  @type t :: %__MODULE__{
          id: String.t(),
          name: String.t(),
          scope: String.t(),
          resource: String.t(),
          run: (-> [String.t() | {:note, String.t()} | {:unverifiable, String.t()}])
        }
end
