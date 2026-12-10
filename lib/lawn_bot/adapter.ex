defmodule LawnBot.Adapter do
  @moduledoc """
  The behaviour for LawnBot adapters.

  An adapter should be a process (or a supervision tree) that connects to a platform and receives
  events. It should then convert the platform-specific event payloads into `LawnBot.Event` structs
  and dispatch them to the registered handlers.
  """

  @doc """
  Validate the adapter options. This function is called before the adapter is started, and should
  return `{:ok, validated_options}` if the options are valid, or `{:error, reason}` if they are not.
  """
  @callback validate_options(opts :: keyword()) ::
              {:ok, keyword()} | {:error, NimbleOptions.ValidationError.t()}
end
