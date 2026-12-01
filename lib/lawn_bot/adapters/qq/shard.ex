defmodule LawnBot.Adapters.QQ.Shard do
  @moduledoc """
  A `WebSockex` process that manages a single shard of the QQ bot connection.

  It handles the WebSocket connection, authentication, heartbeat, and event dispatching for a
  specific shard.
  """

  use WebSockex

  alias :persistent_term, as: PersistentTerm
  alias LawnBot.Adapters.QQ.API
  alias LawnBot.Adapters.QQ.Utils
  alias LawnBot.TokenStore

  require Logger

  @hello_timeout_ms 10_000

  defstruct [
    :name,
    :shard_id,
    session_id: nil,
    heartbeat_interval: :infinity,
    heartbeat_ref: nil,
    auth_ref: nil,
    hello_ref: nil,
    conn_epoch: 0,
    seq: nil,
    awaiting_ack?: false
  ]

  @typedoc """
  A struct representing the state of a QQ bot shard connection.

  - `name`: the name of the bot, used to fetch configuration and token from ETS or Persistent Term.
  - `shard_id`: the ID of the shard, used to identify which shard this process is managing.
  - `session_id`: the session ID for resuming connections, if available.
  - `heartbeat_interval`: the interval in milliseconds for sending heartbeats to the QQ gateway.
  - `heartbeat_ref`: a reference to the heartbeat timer.
  - `auth_ref`: a reference to the authentication timer.
  - `hello_ref`: a reference to the hello timer. If timeout, the shard will reconnect.
  - `seq`: the last sequence number received from the QQ gateway, used for resuming connections and
    acknowledging events.
  - `awaiting_ack?`: a boolean indicating whether the shard is currently awaiting an ACK from the QQ
    gateway for a heartbeat.
  - `conn_epoch`: the connection epoch, used to distinguish between different connection attempts.

    For example, if:

    ```
    A connection A is established ->
    a timer T is set to authenticate (e.g., not the first shard)
    -> connection A unexpectedly disconnects
    -> connection B is established
    -> the timer T fires
    ```

    The timer T should be ignored, because it belongs to the previous connection A.
  """
  @type t() :: %__MODULE__{
          name: atom(),
          shard_id: non_neg_integer(),
          session_id: String.t() | nil,
          heartbeat_interval: timeout(),
          heartbeat_ref: reference() | nil,
          auth_ref: reference() | nil,
          hello_ref: reference() | nil,
          conn_epoch: non_neg_integer(),
          seq: non_neg_integer() | nil,
          awaiting_ack?: boolean()
        }

  @spec start_link(t()) :: {:ok, pid()} | {:error, term()}
  def start_link(state) do
    opts = [
      async: true,
      handle_initial_conn_failure: true,
      name: via_tuple(state.name, state.shard_id)
    ]

    gateway_url = PersistentTerm.get({state.name, :gateway_url})
    WebSockex.start_link(gateway_url, __MODULE__, state, opts)
  end

  def child_spec(state) do
    %{
      id: {__MODULE__, state.shard_id},
      start: {__MODULE__, :start_link, [state]}
    }
  end

  @impl WebSockex
  def handle_connect(_conn, state) do
    state =
      state
      |> cancel_timer([:heartbeat_ref, :auth_ref, :hello_ref])
      |> Map.put(:awaiting_ack?, false)
      |> Map.update!(:conn_epoch, &(&1 + 1))

    state = start_timer(state, :hello_ref, :hello_timeout, @hello_timeout_ms)

    {:ok, state}
  end

  @impl WebSockex
  @spec handle_frame(WebSockex.frame(), t()) :: {:ok, t()} | {:reply, {:text, String.t()}, t()}
  def handle_frame({:text, text}, state) do
    case JSON.decode(text) do
      {:ok, payload} when is_map(payload) ->
        handle_payload(payload, state)

      {:ok, _other} ->
        Logger.warning("Ignoring non-object QQ gateway payload")
        {:ok, state}

      {:error, _reason} ->
        Logger.warning("Ignoring invalid QQ gateway JSON")
        {:ok, state}
    end
  end

  def handle_frame(_frame, state), do: {:ok, state}

  @impl WebSockex
  @spec handle_info(
          {:authenticate, non_neg_integer()}
          | {:heartbeat, non_neg_integer()}
          | {:hello_timeout, non_neg_integer()}
          | term(),
          t()
        ) ::
          {:ok, t()} | {:reply, {:text, String.t()}, t()} | {:close, t()}
  def handle_info({:authenticate, epoch}, %{conn_epoch: epoch} = state), do: authenticate(state)

  def handle_info({:heartbeat, epoch}, %{conn_epoch: epoch} = state), do: heartbeat(state)

  def handle_info({:hello_timeout, epoch}, %{conn_epoch: epoch, hello_ref: ref} = state)
      when is_reference(ref) do
    Logger.warning("Hello timed out on #{shard_name(state)}, reconnecting")
    {:close, %{state | hello_ref: nil}}
  end

  def handle_info(_message, state), do: {:ok, state}

  defp authenticate(state) do
    access_token = TokenStore.get(state.name)

    {action, payload} =
      case state.session_id do
        nil -> {"identifying", identify_payload(access_token, state.name, state.shard_id)}
        session_id -> {"resuming", resume_payload(access_token, session_id, state.seq)}
      end

    Logger.info("#{shard_name(state)} #{action}")
    {:reply, {:text, JSON.encode!(payload)}, schedule_heartbeat(%{state | awaiting_ack?: false})}
  end

  defp heartbeat(state) do
    if state.awaiting_ack? do
      Logger.warning("ACK missed on #{shard_name(state)}, reconnecting to resume")
      {:close, %{state | awaiting_ack?: false}}
    else
      state = schedule_heartbeat(%{state | awaiting_ack?: true})
      {:reply, heartbeat_frame(state), state}
    end
  end

  @impl WebSockex
  def handle_cast(_message, state), do: {:ok, state}

  @impl WebSockex
  def handle_disconnect(status, state) do
    delay = LawnBot.Utils.exp_backoff(status.attempt_number)
    Logger.warning("#{shard_name(state)} disconnected, reconnecting in #{delay}ms")
    Process.sleep(delay)
    {:reconnect, state}
  end

  # Dispatch：记录 seq（心跳与 Resume 都需要），READY 时保存 session_id。
  @spec handle_payload(map(), t()) ::
          {:ok, t()} | {:reply, {:text, String.t()}, t()} | {:close, t()}
  defp handle_payload(%{"op" => 0} = payload, state) do
    state = update_seq(payload, state)

    case payload do
      %{"t" => "READY", "d" => %{"session_id" => session_id}} ->
        Logger.info("READY on #{shard_name(state)}")
        {:ok, %{state | session_id: session_id}}

      %{"t" => "RESUMED"} ->
        Logger.info("RESUMED on #{shard_name(state)}, from seq #{state.seq}")
        {:ok, state}

      %{"t" => _} ->
        handle_event(payload, state)
        {:ok, state}

      _ ->
        Logger.debug("Unknown payload on #{shard_name(state)}.")
        {:ok, state}
    end
  end

  # 服务端主动下发的心跳请求，立即回包。
  defp handle_payload(%{"op" => 1}, state),
    do: {:reply, heartbeat_frame(state), %{state | awaiting_ack?: true}}

  # 服务端要求重连，重连后用 Resume 继续，不丢事件。
  defp handle_payload(%{"op" => 7}, state) do
    Logger.info("#{shard_name(state)} asked to reconnect by gateway")
    {:close, state}
  end

  # Identify/Resume 被拒绝：丢弃会话，下次连接重新 Identify。
  defp handle_payload(%{"op" => 9}, state) do
    Logger.warning("Invalid Session on #{shard_name(state)}, falling back to a fresh Identify")
    {:close, %{state | session_id: nil, seq: nil, awaiting_ack?: false}}
  end

  # Hello：心跳周期以此为准，延时后发起 Identify/Resume。
  defp handle_payload(%{"op" => 10, "d" => %{"heartbeat_interval" => interval}}, state) do
    state =
      state
      |> cancel_timer(:hello_ref)
      |> Map.merge(%{heartbeat_interval: interval, awaiting_ack?: false})

    Logger.info("Hello on #{shard_name(state)}, heartbeat interval #{interval}ms")
    {:ok, schedule_authenticate(state)}
  end

  # 心跳 ACK。
  defp handle_payload(%{"op" => 11}, state), do: {:ok, %{state | awaiting_ack?: false}}

  defp handle_payload(%{"op" => op}, state) do
    Logger.debug("#{shard_name(state)} ignoring op=#{op}")
    {:ok, state}
  end

  defp via_tuple(name, shard_id),
    do: {:via, Registry, {LawnBot.AdapterRegistry, {__MODULE__, name, shard_id}}}

  @spec update_seq(nil | non_neg_integer() | map(), t()) :: t()
  defp update_seq(nil, state), do: state

  defp update_seq(seq, state) when is_integer(seq) do
    case state.seq do
      nil -> %{state | seq: seq}
      old_seq when is_integer(old_seq) and old_seq < seq -> %{state | seq: seq}
      _ -> state
    end
  end

  defp update_seq(payload, state) when is_map(payload),
    do: update_seq(Map.fetch!(payload, "s"), state)

  defp schedule_authenticate(state) do
    concurrency = PersistentTerm.get({state.name, :max_concurrency})
    delay = round(state.shard_id * 5_000 / concurrency) + :rand.uniform(1000)
    start_timer(state, :auth_ref, :authenticate, delay)
  end

  defp schedule_heartbeat(state) do
    delay = state.heartbeat_interval
    start_timer(state, :heartbeat_ref, :heartbeat, delay)
  end

  defp start_timer(state, key, message, delay) do
    state = cancel_timer(state, key)
    %{state | key => Process.send_after(self(), {message, state.conn_epoch}, delay)}
  end

  defp cancel_timer(state, key) when is_atom(key) do
    case Map.get(state, key) do
      nil ->
        state

      ref ->
        Process.cancel_timer(ref)
        %{state | key => nil}
    end
  end

  defp cancel_timer(state, keys) when is_list(keys),
    do: Enum.reduce(keys, state, fn key, acc -> cancel_timer(acc, key) end)

  defp heartbeat_frame(state), do: {:text, JSON.encode!(%{"op" => 1, "d" => state.seq})}

  @spec shard_name(t()) :: String.t()
  defp shard_name(%__MODULE__{shard_id: shard_id, name: name}) do
    workers = PersistentTerm.get({name, :workers})
    "#{Utils.bot_name(name)} worker #{shard_id + 1}/#{workers}"
  end

  # Construct OpCode 2 "Identify" payload, using `access_token` and `shard_id`.
  @spec identify_payload(String.t(), atom(), non_neg_integer()) :: map()
  defp identify_payload(access_token, name, shard_id) do
    workers = PersistentTerm.get({name, :workers})

    %{
      "op" => 2,
      "d" => %{
        "token" => access_token,
        "intents" => PersistentTerm.get({name, :permissions}),
        "shard" => [shard_id, workers],
        "properties" => %{
          "$os" => PersistentTerm.get({name, :os}),
          "$browser" => PersistentTerm.get({name, :browser}),
          "$device" => PersistentTerm.get({name, :device})
        }
      }
    }
  end

  # Construct OpCode 6 "Resume" payload, using `session_id` and `seq` to recover missed events
  # during disconnection.
  @spec resume_payload(String.t(), String.t(), non_neg_integer() | nil) :: map()
  defp resume_payload(access_token, session_id, seq) do
    %{
      "op" => 6,
      "d" => %{
        "token" => access_token,
        "session_id" => session_id,
        "seq" => seq
      }
    }
  end

  defp handle_event(payload, state) do
    name = state.name
    task_supervisor = Utils.task_supervisor_via_tuple(name)
    handler = :persistent_term.get(name, nil)

    Task.Supervisor.start_child(task_supervisor, fn ->
      payload |> LawnBot.Adapters.QQ.EventProcess.to_event() |> handler.() |> handle_response(name)
    end)
  end

  @spec handle_response(LawnBot.Response.t(), module()) :: :ok
  defp handle_response(%LawnBot.Response{action: action} = response, name)
       when action == :reply or action == :new_message do
    case API.send_message(name, TokenStore.get(name), response) do
      :ok ->
        :ok

      {:error, reason} ->
        case reason do
          {:qq_api, status, code, _message} ->
            Logger.warning("Failed to send QQ message: HTTP #{status}, #{code}")

          {:unexpected_response, status, _response} ->
            Logger.warning("Failed to send QQ message: HTTP #{status}, unexpected response")

          _error ->
            Logger.warning("Failed to send QQ message")
        end
    end
  end

  defp handle_response(_response, _name), do: :ok
end
