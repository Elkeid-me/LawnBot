defmodule LawnBot.ApplicationTest do
  use ExUnit.Case, async: false

  alias LawnBot.Adapters.QQ
  alias LawnBot.TestReqStub

  @moduletag capture_log: true

  setup_all do
    was_running? = Process.whereis(LawnBot.Supervisor) != nil
    previous_gateways = Elixir.Application.get_env(:lawn_bot, :gateways)

    stop_application()

    on_exit(fn ->
      restore_gateways(previous_gateways)

      if was_running? do
        case LawnBot.Application.start(:normal, []) do
          {:ok, _pid} -> :ok
          {:error, reason} -> raise "failed to restore LawnBot application: #{inspect(reason)}"
        end
      end
    end)

    :ok
  end

  setup do
    previous_gateways = Elixir.Application.get_env(:lawn_bot, :gateways)
    Elixir.Application.delete_env(:lawn_bot, :gateways)

    on_exit(fn ->
      stop_application()
      restore_gateways(previous_gateways)
    end)

    :ok
  end

  test "refuses to start without gateways" do
    assert {:error, :no_gateways_configured} = LawnBot.Application.start(:normal, [])
  end

  test "refuses to start with a non-list gateways value" do
    Elixir.Application.put_env(:lawn_bot, :gateways, %{})

    assert {:error, :no_gateways_configured} = LawnBot.Application.start(:normal, [])
  end

  test "refuses to start with an empty gateways list" do
    Elixir.Application.put_env(:lawn_bot, :gateways, [])

    assert {:error, :no_gateways_configured} = LawnBot.Application.start(:normal, [])
  end

  test "starts the shared infrastructure without adapters" do
    Elixir.Application.put_env(:lawn_bot, :gateways, qq: [])

    assert {:ok, supervisor} = LawnBot.Application.start(:normal, [])
    assert supervisor == Process.whereis(LawnBot.Supervisor)
    assert is_pid(Process.whereis(LawnBot.AdapterRegistry))
    assert is_pid(Process.whereis(LawnBot.Finch))
    assert is_pid(Process.whereis(LawnBot.AdapterSupervisor))
    assert :ets.whereis(LawnBot.TokenStore.table_name()) != :undefined
    assert %{active: 0} = DynamicSupervisor.count_children(LawnBot.AdapterSupervisor)

    assert :ok = Supervisor.stop(supervisor)
  end

  test "ignores malformed gateway entries" do
    Elixir.Application.put_env(:lawn_bot, :gateways, ["not-a-gateway", qq: []])

    assert {:ok, _supervisor} = LawnBot.Application.start(:normal, [])
    assert %{active: 0} = DynamicSupervisor.count_children(LawnBot.AdapterSupervisor)
  end

  test "logs adapter validation errors without exposing credentials and keeps the app running" do
    secret = "startup-private-secret"
    options = [app_id: "app", client_secret: secret, name: :SecretBot, invalid: true]
    Elixir.Application.put_env(:lawn_bot, :gateways, qq: [options])

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, _supervisor} = LawnBot.Application.start(:normal, [])
      end)

    assert log =~ "Failed to start adapter for platform qq"
    refute log =~ secret
    assert is_pid(Process.whereis(LawnBot.Supervisor))
    assert %{active: 0} = DynamicSupervisor.count_children(LawnBot.AdapterSupervisor)
  end

  test "continues starting configured adapters after an earlier adapter fails" do
    previous_req_options = Elixir.Application.fetch_env(:req, :default_options)
    Elixir.Application.put_env(:req, :default_options, adapter: TestReqStub)

    token_path = "/app/getAppAccessToken"
    gateway_path = "/gateway/bot"

    :persistent_term.put({TestReqStub, token_path}, fn _request ->
      Req.Response.new(
        status: 200,
        body: %{"access_token" => "access-token", "expires_in" => 7_200}
      )
    end)

    :persistent_term.put({TestReqStub, gateway_path}, fn _request ->
      Req.Response.new(
        status: 200,
        body: %{
          "url" => "ws://127.0.0.1:1/gateway",
          "session_start_limit" => %{"max_concurrency" => 1, "remaining" => 1}
        }
      )
    end)

    on_exit(fn ->
      :persistent_term.erase({TestReqStub, token_path})
      :persistent_term.erase({TestReqStub, gateway_path})

      case previous_req_options do
        {:ok, options} -> Elixir.Application.put_env(:req, :default_options, options)
        :error -> Elixir.Application.delete_env(:req, :default_options)
      end
    end)

    first = [app_id: "app-1", client_secret: "secret-1", name: :RestoredFirst]
    second = [app_id: "app-2", client_secret: "secret-2", name: :RestoredSecond]
    invalid = [app_id: "app-3", client_secret: "secret-3", name: :InvalidThird, invalid: true]
    Elixir.Application.put_env(:lawn_bot, :gateways, qq: [first, invalid, second])

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, _supervisor} = LawnBot.Application.start(:normal, [])
      end)

    assert length(Regex.scan(~r/Failed to start adapter for platform qq/, log)) == 1

    assert [{_first_pid, _}] =
             Registry.lookup(LawnBot.AdapterRegistry, {QQ, :RestoredFirst})

    assert [{_second_pid, _}] =
             Registry.lookup(LawnBot.AdapterRegistry, {QQ, :RestoredSecond})
  end

  defp stop_application do
    case Process.whereis(LawnBot.Supervisor) do
      nil ->
        :ok

      pid ->
        try do
          Supervisor.stop(pid)
        catch
          :exit, _reason -> :ok
        end
    end
  end

  defp restore_gateways(nil), do: Elixir.Application.delete_env(:lawn_bot, :gateways)

  defp restore_gateways(gateways), do: Elixir.Application.put_env(:lawn_bot, :gateways, gateways)
end
