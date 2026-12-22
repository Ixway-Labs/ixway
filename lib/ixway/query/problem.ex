defmodule Ixway.Query.Problem do
  @moduledoc """
  One thing wrong with a spec, and where: the `path` is the key in the wire
  form (`aggregate[1]`, `where.and[0].model`, `time_range`), so a builder
  can underline it and a model can correct it.

  A problem found in a typed query (`Ixway.Query.Text`) also carries the
  `span` of the text it concerns — `{start, stop}` character offsets, stop
  exclusive — so the text box can point at it. A problem read from a map has
  no text to point into and leaves it `nil`.
  """

  @type span :: {start :: non_neg_integer(), stop :: non_neg_integer()}
  @type t :: %__MODULE__{path: String.t(), message: String.t(), span: span() | nil}

  @enforce_keys [:path, :message]
  defstruct [:path, :message, span: nil]

  @doc "A problem at a path."
  @spec new(path :: String.t(), message :: String.t()) :: t()
  def new(path, message), do: %__MODULE__{path: path, message: message}

  @doc "A problem at a path and at a span of the text it came from."
  @spec new(path :: String.t(), message :: String.t(), span :: span() | nil) :: t()
  def new(path, message, span), do: %__MODULE__{path: path, message: message, span: span}

  @doc "The wire form. `span` appears only on a problem that has one, as `[start, stop]`."
  @spec to_map(problem :: t()) :: map()
  def to_map(%__MODULE__{path: path, message: message, span: nil}),
    do: %{path: path, message: message}

  def to_map(%__MODULE__{path: path, message: message, span: {start, stop}}),
    do: %{path: path, message: message, span: [start, stop]}
end
