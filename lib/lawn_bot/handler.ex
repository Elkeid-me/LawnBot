defmodule LawnBot.Handler do
  @moduledoc """
  Defines the behaviour for handling events in LawnBot adapters.

  Adapters accept a list of handlers. They are invoked in order, and earlier
  modules take precedence: a handler returning `action: :ignore` passes the
  event to the next handler, while any other response stops the chain and is
  sent to the platform. If every handler ignores the event, the final result is
  `action: :ignore`.

  A handler may also expose a command through `command/0`. Platforms that
  support command panels use it to build the panel shown to users. Handlers
  that do not define a command return `nil` by default, so `use LawnBot.Handler`
  is preferred over `@behaviour LawnBot.Handler`.
  """

  @callback handle_event(event :: LawnBot.Event.t()) :: LawnBot.Response.t()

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
