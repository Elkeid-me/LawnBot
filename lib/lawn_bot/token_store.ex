defmodule LawnBot.TokenStore do
  @moduledoc """
  Stores the authentication token of each adapter in ETS for fast concurrent read access.

  All adapters share the same ETS table, distinguished by the adapter name.
  Application startup owns the table lifecycle, and callers may safely request
  the existing table when the application is already running.
  """

  alias :ets, as: ETS

  @table_name :auth_tokens

  @type adapter() :: atom()

  @doc """
  Creates the shared ETS table for storing authentication tokens, or returns
  the existing table when the application is already running.

  The table is public and named so adapter processes can read and refresh tokens concurrently.

  Returns the existing or newly created ETS table name.
  """
  @spec new() :: atom()
  def new do
    case ETS.whereis(@table_name) do
      :undefined -> ETS.new(@table_name, [:set, :public, :named_table, read_concurrency: true])
      _table -> @table_name
    end
  end

  @doc """
  Stores the authentication token for the given adapter name.
  """
  @spec put(adapter(), String.t()) :: true
  def put(name, access_token), do: ETS.insert(@table_name, {name, access_token})

  @doc """
  Retrieves the authentication token for the given adapter name.
  """
  @spec get(adapter()) :: String.t()
  def get(name), do: ETS.lookup_element(@table_name, name, 2)

  if Mix.env() != :prod do
    @doc """
    Returns the ETS table name for testing purposes.

    > #### Warning {: .warning}
    >
    > This function is **NOT** available in the production environment.
    """
    @spec table_name() :: atom()
    def table_name, do: @table_name
  end
end
