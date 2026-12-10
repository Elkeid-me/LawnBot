defmodule LawnBot.Handler do
  @moduledoc """
  Defines the behaviour for handling events in LawnBot adapters.
  """

  @doc """
  Handles an event and returns a response.

  The response's `action` field determines whether the event is passed to the
  next handler or sent to the platform. handlers. They are invoked in order,
  and earlier modules take precedence: a handler returning `action: :ignore`
  passes the event to the next handler. If every handler ignores the event,
  the final result is `action: :ignore`.
  """
  @callback handle_event(event :: LawnBot.Event.t()) :: LawnBot.Response.t()

  @doc """
  Returns the command(s) exposed by the handler.

  Platforms that support command panels use it to build the panel shown to users.
  Handlers that do not define a command return `nil` by default.
  """
  @callback command() :: [%{name: String.t(), description: String.t()}] | nil

  defmacro __using__(_opts) do
    quote do
      @behaviour LawnBot.Handler

      @impl LawnBot.Handler
      def command, do: nil

      defoverridable command: 0
    end
  end

  @doc """
  Dispatches `event` to `handlers` in order, stopping at the first response
  whose action is not `:ignore`.
  """
  @spec handle_event([module()], LawnBot.Event.t()) :: LawnBot.Response.t()
  def handle_event(handlers, event) do
    Enum.reduce_while(handlers, %LawnBot.Response{action: :ignore}, fn handler, ignored ->
      case handler.handle_event(event) do
        %LawnBot.Response{action: :ignore} -> {:cont, ignored}
        response -> {:halt, response}
      end
    end)
  end
end
