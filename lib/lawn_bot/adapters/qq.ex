defmodule LawnBot.Adapters.QQ do
  @moduledoc """
  The QQ adapter for LawnBot. Using official QQ Bot API to receive (WebSocket) and send messages.
  """

  @behaviour LawnBot.Adapter

  use Supervisor

  alias :ets, as: ETS
  alias :persistent_term, as: PersistentTerm
  alias LawnBot.Adapters.QQ.Coordinator
  alias LawnBot.Adapters.QQ.Utils

  require Logger

  @typedoc """
  Set of valid permissions for QQ Bot API. See [QQ 机器人官方文档 | 事件订阅 Intents](https://bot.q.qq.com/wiki/develop/api-v2/dev-prepare/event-emit/payload.html#事件订阅-intents) for details.
  """
  @type valid_permissions ::
          :guilds
          | :guild_members
          | :guild_messages
          | :guild_message_reactions
          | :direct_message
          | :group_and_c2c
          | :interaction
          | :message_audit
          | :forums_event
          | :audio_action
          | :public_guild_messages

  @permissions %{
    guilds: 1,
    guild_members: 2,
    guild_messages: 512,
    guild_message_reactions: 1_024,
    direct_message: 4_096,
    group_and_c2c: 33_554_432,
    interaction: 67_108_864,
    message_audit: 134_217_728,
    forums_event: 268_435_456,
    audio_action: 536_870_912,
    public_guild_messages: 1_073_741_824
  }

  @default_permissions [:guilds, :guild_members, :public_guild_messages]

  @options_schema NimbleOptions.new!(
                    app_id: [
                      type: {:custom, LawnBot.Utils, :check_empty_string, []},
                      type_spec: quote(do: String.t()),
                      type_doc: "`t:String.t/0`, and must be non-empty",
                      required: true,
                      doc: "QQ Bot APP ID",
                      redact: true
                    ],
                    client_secret: [
                      type: {:custom, LawnBot.Utils, :check_empty_string, []},
                      type_spec: quote(do: String.t()),
                      type_doc: "`t:String.t/0`, and must be non-empty",
                      required: true,
                      doc: "QQ Bot Client Secret.",
                      redact: true
                    ],
                    name: [
                      type: :atom,
                      required: true,
                      doc: "Adapter instance name, used to distinguish different bots."
                    ],
                    handlers: [
                      type: {:list, :atom},
                      type_spec: quote(do: [module()]),
                      type_doc: "list of `t:module/0`",
                      required: false,
                      default: [LawnBot.ExampleHandler],
                      doc:
                        "Event handlers, a list of modules implementing `LawnBot.Handler`. " <>
                          "Earlier modules take precedence."
                    ],
                    os: [
                      type: :string,
                      type_spec: quote(do: String.t()),
                      required: false,
                      default: to_string(elem(:os.type(), 1)),
                      doc: "`$os` field during authentication. No actual effect."
                    ],
                    browser: [
                      type: :string,
                      type_spec: quote(do: String.t()),
                      required: false,
                      default: "LawnBot",
                      doc: "`$browser` field during authentication. No actual effect."
                    ],
                    device: [
                      type: :string,
                      type_spec: quote(do: String.t()),
                      required: false,
                      default: "LawnBot",
                      doc: "`$device` field during authentication. No actual effect."
                    ],
                    permissions: [
                      type: {:list, {:in, Map.keys(@permissions)}},
                      type_spec: quote(do: [valid_permissions()]),
                      type_doc: "list of `t:valid_permissions/0`",
                      required: false,
                      default: @default_permissions,
                      doc: "List of event permissions to subscribe to."
                    ],
                    workers: [
                      type: :pos_integer,
                      required: false,
                      default: 1,
                      doc: "Number of shard workers for the bot."
                    ]
                  )

  @typedoc "Supported options:\n#{NimbleOptions.docs(@options_schema)}"
  @type options() :: [unquote(NimbleOptions.option_typespec(@options_schema))]

  @api_base_url "https://api.bot.qq.com"

  @impl LawnBot.Adapter
  @spec validate_options(options()) ::
          {:ok, options()} | {:error, NimbleOptions.ValidationError.t()}
  def validate_options(opts) do
    if Keyword.keyword?(opts) do
      NimbleOptions.validate(opts, @options_schema)
    else
      {:error, %NimbleOptions.ValidationError{message: "Expected a keyword list"}}
    end
  end

  @spec start_link(options()) :: Supervisor.on_start()
  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)
    Supervisor.start_link(__MODULE__, opts, name: via_tuple(name))
  end

  @spec child_spec(options()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: {__MODULE__, Keyword.fetch!(opts, :name)},
      start: {__MODULE__, :start_link, [opts]}
    }
  end

  @impl Supervisor
  @spec init(options()) :: {:ok, {Supervisor.sup_flags(), [Supervisor.child_spec()]}}
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    Logger.info("Starting #{Utils.bot_name(name)}")
    store_configs(opts, name)
    start_children(opts, name)
  end

  @spec store_configs(options(), atom()) :: :ok
  defp store_configs(opts, name) do
    handlers = Keyword.fetch!(opts, :handlers)
    tids = handlers |> Stream.map(& &1.ets_table_name()) |> Enum.map(&create_ets_table/1)
    fusion_handler = Enum.zip(handlers, tids)
    PersistentTerm.put(name, &LawnBot.Handler.handle_event(fusion_handler, &1))
    PersistentTerm.put({name, :handlers}, handlers)

    Enum.each(
      [:app_id, :client_secret, :workers, :os, :browser, :device],
      &PersistentTerm.put({name, &1}, Keyword.fetch!(opts, &1))
    )

    permissions =
      opts
      |> Keyword.fetch!(:permissions)
      |> Enum.reduce(0, fn permission, acc -> acc + Map.get(@permissions, permission) end)

    PersistentTerm.put({name, :permissions}, permissions)
  end

  @spec create_ets_table(nil) :: nil
  defp create_ets_table(nil), do: nil

  @spec create_ets_table({atom(), [term()]}) :: ETS.tid()
  defp create_ets_table({name, opts}) do
    opts =
      (opts ++ [:public])
      |> Stream.reject(&(&1 == :named_table or &1 == :protected or &1 == :private))
      |> Enum.uniq()

    ETS.new(name, opts)
  end

  @spec start_children(options(), atom()) ::
          {:ok, {Supervisor.sup_flags(), [Supervisor.child_spec()]}}
  defp start_children(opts, name) do
    task_supervisor_name = Utils.task_supervisor_via_tuple(name)

    finch_pool = Finch.Pool.new(@api_base_url, tag: name)
    pool_size = Keyword.fetch!(opts, :workers) * 16

    shard_supervisor_name = Utils.shard_supervisor_via_tuple(name)

    children = [
      {Task.Supervisor, name: task_supervisor_name},
      {Finch.Pool, finch: LawnBot.Finch, pool: finch_pool, size: pool_size},
      {DynamicSupervisor, strategy: :one_for_one, max_seconds: 30, name: shard_supervisor_name},
      {Coordinator, name}
    ]

    Supervisor.init(children, strategy: :rest_for_one, max_restarts: 3, max_seconds: 30)
  end

  @spec via_tuple(atom()) :: {:via, Registry, {Registry.registry(), {__MODULE__, atom()}}}
  defp via_tuple(name), do: {:via, Registry, {LawnBot.AdapterRegistry, {__MODULE__, name}}}
end
