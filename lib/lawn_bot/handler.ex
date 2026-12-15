defmodule LawnBot.Handler do
  @moduledoc """
  Defines the behaviour for handling events in LawnBot adapters.
  """

  alias :ets, as: ETS

  @doc """
  Handles an event and returns a response.

  The first argument is the event to handle, and the second argument is the ETS table tid
  (or `nil`, if no ETS table is used).

  The response's `action` field determines whether the event is passed to the next handler
  or sent to the platform. handlers. They are invoked in order, and earlier modules take
  precedence: a handler returning `action: :ignore` passes the event to the next handler.
  If every handler ignores the event, the final result is `action: :ignore`.
  """
  @callback handle_event(event :: LawnBot.Event.t(), ets_table_tid :: ETS.tid() | nil) ::
              LawnBot.Response.t()

  @doc """
  Returns the command(s) exposed by the handler. Optional.

  Platforms that support command panels use it to build the panel shown to users. Handlers
  that do not define a command return `nil` by default.
  """
  @callback command() :: [%{name: String.t(), description: String.t()}] | nil

  @typep type() :: :set | :ordered_set | :bag | :duplicate_bag
  @typep access() :: :public | :protected | :private
  @typep tweaks() ::
           {:write_concurrency, boolean() | :auto}
           | {:read_concurrency, boolean()}
           | {:decentralized_counters, boolean()}
           | :compressed
  @typep option() ::
           type()
           | access()
           | :named_table
           | {:keypos, pos_integer()}
           | {:heir, :none}
           | {:heir, pid()}
           | {:heir, pid(), term()}
           | tweaks()

  @doc """
  The name and options of the ETS table used by the handler to store state. Optional.

  Each Adapter creates an ETS table for the Handler that defines `ets_table`.

  Note that the first element of the return value of this function is not the name of the ETS
  table. Instead, an anonymous table is created, and its `t::ets.tid/0` is passed directly to
  `handle_event`.

  `:named_table` is not allowed in the options, and `:public` is always added to the options.
  So `:private` and `:protected` are not allowed in the options either.

  Handlers that do not require an ETS table return `nil` by default.
  """
  @callback ets_table_name() :: {atom(), [option()]} | nil

  defmacro __using__(_opts) do
    quote do
      @behaviour LawnBot.Handler

      @impl LawnBot.Handler
      @spec command() :: [%{name: String.t(), description: String.t()}] | nil
      def command, do: nil

      @impl LawnBot.Handler
      @spec ets_table_name() :: {atom(), [term()]} | nil
      def ets_table_name, do: nil

      defoverridable command: 0
      defoverridable ets_table_name: 0
    end
  end

  @doc """
  Dispatches `event` to `handlers` in order, stopping at the first response
  whose action is not `:ignore`.
  """
  @spec handle_event([{module(), ETS.tid() | nil}], LawnBot.Event.t()) :: LawnBot.Response.t()
  def handle_event(fusion_handler, event) do
    Enum.reduce_while(fusion_handler, %LawnBot.Response{action: :ignore}, fn {handler, tid},
                                                                             ignored ->
      case handler.handle_event(event, tid) do
        %LawnBot.Response{action: :ignore} -> {:cont, ignored}
        response -> {:halt, response}
      end
    end)
  end
end
