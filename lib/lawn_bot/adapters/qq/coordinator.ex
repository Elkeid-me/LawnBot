defmodule LawnBot.Adapters.QQ.Coordinator do
  @moduledoc """
  A GenServer that coordinates the lifecycle of a QQ bot, including authentication and gateway management.
  """

  use GenServer

  alias :persistent_term, as: PersistentTerm
  alias LawnBot.Adapters.QQ
  alias LawnBot.Adapters.QQ.API
  alias LawnBot.Adapters.QQ.Utils
  alias LawnBot.TokenStore

  require Logger

  @token_refresh_margin 30
  @panel_scopes ["c2c", "group"]
  @panel_name_limit 14
  @panel_description_limit 30

  @type state() :: %{
          name: atom(),
          attempt_number: non_neg_integer(),
          refresh_ref: reference() | nil
        }

  @spec start_link(atom()) :: {:ok, pid()} | {:error, term()}
  def start_link(name), do: GenServer.start_link(__MODULE__, name, name: via_tuple(name))

  @impl GenServer
  @spec init(atom()) :: {:ok, state(), {:continue, :bootstrap}}
  def init(name) do
    state = %{name: name, attempt_number: 0, refresh_ref: nil}
    {:ok, state, {:continue, :bootstrap}}
  end

  @doc "Coordinator 进程在 Registry 中的名字。"
  @spec via_tuple(module()) ::
          {:via, Registry, {LawnBot.AdapterRegistry, {__MODULE__, module()}}}
  def via_tuple(name), do: {:via, Registry, {LawnBot.AdapterRegistry, {__MODULE__, name}}}

  @doc "Launch coordinator asynchronously."
  @impl GenServer
  @spec handle_continue(:bootstrap, state()) :: {:noreply, state()}
  def handle_continue(:bootstrap, state), do: bootstrap(state)

  @impl GenServer
  @spec handle_info(:refresh_token | term(), state()) ::
          {:noreply, state()} | {:noreply, state(), :hibernate}
  def handle_info(:refresh_token, state) do
    name = state.name

    case API.fetch_access_token(state.name) do
      {:ok, auth} ->
        Logger.info("Refreshed token for #{Utils.bot_name(name)}")
        TokenStore.put(name, auth.access_token)
        state = state |> schedule_token_refresh(auth.expires_in) |> Map.put(:attempt_number, 0)
        {:noreply, schedule_token_refresh(state, auth.expires_in), :hibernate}

      {:error, error} ->
        log_failure("Failed to refresh token for", name, error)
        state = %{state | attempt_number: state.attempt_number + 1}
        delay = LawnBot.Utils.exp_backoff(state.attempt_number)
        timer = Process.send_after(self(), :refresh_token, delay)
        {:noreply, %{state | refresh_ref: timer}}
    end
  end

  # Retry bootstrap on failure.
  def handle_info(:bootstrap, state), do: bootstrap(state)
  def handle_info(_message, state), do: {:noreply, state}

  @spec bootstrap(state()) :: {:noreply, state()} | {:noreply, state(), :hibernate}
  defp bootstrap(state) do
    case API.fetch_access_token(state.name) do
      {:ok, auth} ->
        TokenStore.put(state.name, auth.access_token)
        register_command_panels(state.name)
        bootstrap_gateway(state, auth)

      {:error, error} ->
        retry_bootstrap(state, error)
    end
  end

  @spec bootstrap_gateway(state(), map()) ::
          {:noreply, state()} | {:noreply, state(), :hibernate}
  defp bootstrap_gateway(state, auth) do
    name = state.name

    case API.fetch_gateway(name, auth.access_token) do
      {:ok, gateway} ->
        %{url: url, max_concurrency: max_concurrency, remaining: remaining} = gateway
        workers = PersistentTerm.get({name, :workers})

        if remaining < workers,
          do: Logger.warning("Available sessions (#{remaining}) is lower than workers=#{workers}.")

        PersistentTerm.put({name, :gateway_url}, url)
        PersistentTerm.put({name, :max_concurrency}, max_concurrency)
        state = state |> schedule_token_refresh(auth.expires_in) |> Map.put(:attempt_number, 0)
        start_workers(name)
        {:noreply, state, :hibernate}

      {:error, error} ->
        retry_bootstrap(state, error)
    end
  end

  @spec retry_bootstrap(state(), term()) :: {:noreply, state()}
  defp retry_bootstrap(state, error) do
    log_failure("Failed to bootstrap", state.name, error)
    state = %{state | attempt_number: state.attempt_number + 1}
    delay = LawnBot.Utils.exp_backoff(state.attempt_number)
    Process.send_after(self(), :bootstrap, delay)
    {:noreply, state}
  end

  @spec register_command_panels(atom()) :: :ok
  defp register_command_panels(name) do
    handlers = PersistentTerm.get({name, :handlers}, [])

    commands =
      handlers
      |> Stream.map(fn handler -> handler.command() end)
      |> Stream.filter(&is_list/1)
      |> Stream.concat()

    {valid_commands, invalid_commands} = Enum.split_with(commands, &valid_command?/1)

    Enum.each(invalid_commands, &warn_command_limits(name, &1))

    if valid_commands == [] do
      :ok
    else
      Enum.each(@panel_scopes, &register_command_panel(name, &1, valid_commands))
    end
  end

  @spec valid_command?(map()) :: boolean()
  defp valid_command?(%{name: command_name, description: description}) do
    String.length(command_name) <= @panel_name_limit and
      String.length(description) <= @panel_description_limit
  end

  @spec warn_command_limits(atom(), map()) :: :ok
  defp warn_command_limits(name, %{name: command_name, description: description}) do
    Logger.warning(
      "Ignoring command #{command_name} of #{Utils.bot_name(name)}: " <>
        "it exceeds the QQ panel limits " <>
        "(name #{String.length(command_name)}/#{@panel_name_limit}, " <>
        "description #{String.length(description)}/#{@panel_description_limit} characters)"
    )
  end

  @spec register_command_panel(atom(), String.t(), [map()]) :: :ok
  defp register_command_panel(name, scope, commands) do
    with {:ok, panels} <- API.fetch_panels(name, scope),
         :ok <- delete_global_panels(name, panels),
         {:ok, _panel_id} <- API.create_panel(name, scope, panel_items(commands)) do
      Logger.info("Registered the #{scope} command panel for #{Utils.bot_name(name)}")
    else
      {:error, error} ->
        log_failure("Failed to register the #{scope} command panel for", name, error)
    end
  end

  @spec delete_global_panels(atom(), [map()]) :: :ok | {:error, term()}
  defp delete_global_panels(name, panels) do
    panels
    |> Enum.filter(&(&1["target_type"] == "all"))
    |> Enum.reduce_while(:ok, fn panel, :ok ->
      case API.delete_panel(name, panel["panel_id"]) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  @spec panel_items([map()]) :: [map()]
  defp panel_items(commands) do
    Enum.map(commands, fn %{name: name, description: description} ->
      %{"type" => "command", "name" => name, "desc" => description}
    end)
  end

  @spec start_workers(atom()) :: :ok
  defp start_workers(name) do
    workers = PersistentTerm.get({name, :workers})

    started =
      0..(workers - 1)
      |> Stream.map(fn worker_id -> start_worker(name, worker_id) end)
      |> Enum.count(&is_pid/1)

    Logger.info("#{Utils.bot_name(name)} started #{started}/#{workers} worker(s)")
  end

  @spec start_worker(atom(), non_neg_integer()) :: pid() | nil
  defp start_worker(name, worker_id) do
    shard_state = %QQ.Shard{
      name: name,
      shard_id: worker_id
    }

    case DynamicSupervisor.start_child(
           Utils.shard_supervisor_via_tuple(name),
           {QQ.Shard, shard_state}
         ) do
      {:ok, pid} ->
        pid

      {:error, {:already_started, pid}} ->
        pid

      {:error, _reason} ->
        Logger.error("Failed to start #{Utils.bot_name(name)} worker #{worker_id}")
        nil
    end
  end

  @spec schedule_token_refresh(state(), pos_integer()) :: state()
  defp schedule_token_refresh(state, expires_in) do
    state =
      case state.refresh_ref do
        nil ->
          state

        ref ->
          Process.cancel_timer(ref)
          %{state | refresh_ref: nil}
      end

    delay = max((expires_in - @token_refresh_margin) * 1_000, 1_000)
    %{state | refresh_ref: Process.send_after(self(), :refresh_token, delay)}
  end

  @spec log_failure(String.t(), atom(), term()) :: :ok
  defp log_failure(prefix, name, error) do
    case error do
      {:qq_api, http_status, code, _message} ->
        Logger.error("#{prefix} #{Utils.bot_name(name)}: HTTP #{http_status}, #{code}")

      {:unexpected_response, http_status, response} ->
        Logger.error(
          "#{prefix} #{Utils.bot_name(name)}: HTTP #{http_status}, unexpected response: " <>
            inspect(response, limit: 20, printable_limit: 500)
        )

      {:invalid_field_type, message} ->
        Logger.error("#{prefix} #{Utils.bot_name(name)}: invalid_field_type: #{message}")

      _error ->
        Logger.error("#{prefix} #{Utils.bot_name(name)}: unexpected error")
    end
  end
end
