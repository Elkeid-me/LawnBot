defmodule LawnBot.HandlerTest do
  use ExUnit.Case, async: true

  alias LawnBot.Handler
  alias LawnBot.Response

  defmodule IgnoreHandler do
    @moduledoc false
    use Handler

    @impl Handler
    def handle_event(_event, nil), do: %Response{action: :ignore}
  end

  defmodule ReplyHandler do
    @moduledoc false
    use Handler

    @impl Handler
    def handle_event(_event, nil), do: %Response{action: :reply, text: "reply"}
  end

  defmodule NewMessageHandler do
    @moduledoc false
    use Handler

    @impl Handler
    def handle_event(_event, nil), do: %Response{action: :new_message, text: "new"}
  end

  defmodule CommandHandler do
    @moduledoc false
    use Handler

    @impl Handler
    def handle_event(_event, nil), do: %Response{action: :ignore}

    @impl Handler
    def command, do: [%{name: "echo", description: "Echo a message"}]
  end

  defmodule BrokenHandler do
    @moduledoc false
    use Handler

    @impl Handler
    def handle_event(_event, nil), do: raise("later handlers must not run")
  end

  defp event do
    %LawnBot.Event{session_id: "session", message_id: "message"}
  end

  test "defaults command/0 to nil" do
    assert IgnoreHandler.command() == nil
  end

  test "returns the command defined by a handler" do
    assert CommandHandler.command() == [%{name: "echo", description: "Echo a message"}]
  end

  test "returns ignore when there are no handlers" do
    assert %Response{action: :ignore} = Handler.handle_event([], [], event())
  end

  test "returns ignore when every handler ignores the event" do
    assert %Response{action: :ignore} =
             Handler.handle_event([IgnoreHandler, IgnoreHandler], [nil, nil], event())
  end

  test "stops at the first handler that responds" do
    assert %Response{action: :reply, text: "reply"} =
             Handler.handle_event(
               [IgnoreHandler, ReplyHandler, BrokenHandler],
               [nil, nil, nil],
               event()
             )

    assert %Response{action: :new_message, text: "new"} =
             Handler.handle_event([NewMessageHandler, BrokenHandler], [nil, nil], event())
  end

  test "treats the order of the list as priority order" do
    assert %Response{action: :new_message, text: "new"} =
             Handler.handle_event([NewMessageHandler, ReplyHandler], [nil, nil], event())
  end
end
