defmodule Ixway.Gateway.NewKeyCapture do
  @moduledoc """
  Whether a new client key captures request content: the
  `gateway.new_key_capture` setting on Data & Privacy.

    * `"on"` — every new client key captures; its creator cannot untick it.
    * `"off"` — every new client key is created with capture off.
    * `"creator_choice"` (default) — the creator chooses, starting ticked.

  It applies only when a key is created: an existing key keeps its stored
  flag, and an edit may still change it. Ixway's own role keys are not client
  keys and keep the capture their issuer sets (off). The global
  `gateway.raw_capture` switch and privacy mode are separate: a key in privacy
  mode stores nothing whatever this says.

  `Ixway.Gateway.Keys` enforces it for every key it prepares. A request that
  asks for the opposite of a locked value is refused with `message/1`, never
  overridden.
  """

  alias Ixway.Operator.Settings

  @typedoc "Whether a new client key has fixed capture or accepts the creator's choice."
  @type policy :: :on | :off | :creator_choice

  @doc "The setting in force."
  @spec policy() :: policy()
  def policy do
    case Settings.value!("gateway.new_key_capture") do
      "on" -> :on
      "off" -> :off
      _creator_choice -> :creator_choice
    end
  end

  @doc "Whether the setting fixes new keys' capture, so a key form shows it locked."
  @spec locked?(policy :: policy()) :: boolean()
  def locked?(policy \\ policy()), do: policy != :creator_choice

  @doc "The capture a new key starts with when its creator does not say."
  @spec default(policy :: policy()) :: boolean()
  def default(policy \\ policy()), do: policy != :off

  @doc """
  The capture a new client key gets: `requested` is the creator's choice, or
  `nil` when they made none. A choice a locked setting forbids is an error.
  """
  @spec resolve(requested :: boolean() | nil, policy :: policy()) ::
          {:ok, boolean()} | {:error, String.t()}
  def resolve(requested, policy \\ policy())
  def resolve(nil, policy), do: {:ok, default(policy)}
  def resolve(requested, :creator_choice) when is_boolean(requested), do: {:ok, requested}
  def resolve(true, :on), do: {:ok, true}
  def resolve(false, :off), do: {:ok, false}
  def resolve(_requested, policy) when policy in [:on, :off], do: {:error, message(policy)}

  @doc "Why a locked key form's capture box cannot change, and why a request was refused."
  @spec message(policy :: :on | :off) :: String.t()
  def message(:on),
    do:
      "Capture is on for every new key: an administrator set New key capture on Data & " <>
        "Privacy to On."

  def message(:off),
    do:
      "Capture is off for every new key: an administrator set New key capture on Data & " <>
        "Privacy to Off."
end
