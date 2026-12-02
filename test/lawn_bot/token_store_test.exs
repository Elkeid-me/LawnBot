defmodule LawnBot.TokenStoreTest do
  use ExUnit.Case, async: false

  alias LawnBot.TokenStore

  setup do
    if :ets.whereis(TokenStore.table_name()) != :undefined do
      :ets.delete(TokenStore.table_name())
    end

    on_exit(fn ->
      if :ets.whereis(TokenStore.table_name()) != :undefined do
        :ets.delete(TokenStore.table_name())
      end
    end)
  end

  test "creates a public, named ETS table" do
    assert TokenStore.new() == TokenStore.table_name()
    assert :ets.info(TokenStore.table_name(), :type) == :set
    assert :ets.info(TokenStore.table_name(), :protection) == :public
    assert :ets.info(TokenStore.table_name(), :named_table)
  end

  test "reuses the existing named table" do
    table = TokenStore.new()
    assert TokenStore.new() == table
  end

  test "stores and retrieves a token by adapter name" do
    TokenStore.new()

    assert TokenStore.put(:FirstBot, "QQBot first")
    assert TokenStore.get(:FirstBot) == "QQBot first"
  end

  test "overwrites the token of an adapter" do
    TokenStore.new()

    assert TokenStore.put(:FirstBot, "QQBot first")
    assert TokenStore.get(:FirstBot) == "QQBot first"

    assert TokenStore.put(:FirstBot, "QQBot second")
    assert TokenStore.get(:FirstBot) == "QQBot second"
  end

  test "keeps the tokens of different adapters isolated" do
    TokenStore.new()

    TokenStore.put(:FirstBot, "QQBot first")
    TokenStore.put(:SecondBot, "QQBot second")

    assert TokenStore.get(:FirstBot) == "QQBot first"
    assert TokenStore.get(:SecondBot) == "QQBot second"
  end

  test "raises when the adapter has no token" do
    TokenStore.new()

    assert_raise ArgumentError, fn -> TokenStore.get(:MissingBot) end
  end

  test "table name should be `:auth_tokens`" do
    assert TokenStore.table_name() == :auth_tokens
  end
end
