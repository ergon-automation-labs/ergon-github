defmodule BotArmyGithub.NATS.DocsSearchResponder do
  @moduledoc """
  NATS responder for GitHub ingestor search and stats queries.

  Subjects:
  - github.docs.search: Search indexed documents
  - github.docs.stats: Get indexing statistics
  """

  require Logger

  alias BotArmyGithub.Indexing.IndexBuilder

  @doc """
  Explicit child spec (2026-12-12). This module starts a GenServer by hand and
  does not `use GenServer`, so it had no `child_spec/1`. The supervisor was
  handed `{Module, args}`, which Elixir rejects with

      The module BotArmyGithub.NATS.DocsSearchResponder was given as a child to a
      supervisor and does not implement child_spec/1

  and `BotArmyGithub.Application.start/2` exited. Measured on air: 31,718
  such exits in `/var/log/bot_army/github_bot.log` — the bot was in a restart
  loop, so its webhook receiver, its PR/issue consumers and its pulse never ran.
  """
  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}
  end

  @doc """
  Start the responder and subscribe to search queries.

  This handler maintains an in-memory index and responds to search requests.
  """
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def init(opts) do
    # Subscribe first, index later (2026-12-12). Building the index in init/1 both
    # failed the application start and, once that was fixed, blocked it: the
    # supervisor waits on the first child, so a walk of the checkout held the
    # whole bot hostage while the webhook port stayed shut. The door answers with
    # an empty index until a build lands.
    # `:get_connection` replies `{:ok, conn}` (or `{:error, :not_connected}`), and
    # Gnat.sub wants the connection itself: passing the tuple raised
    # `FunctionClauseError in GenServer.whereis/1` inside Gnat.sub — the crash that
    # kept this child from starting even after the child_spec existed.
    case GenServer.call(BotArmyLibraryRuntime.NATS.Connection, :get_connection, 5_000) do
      {:ok, conn} ->
        with {:ok, _} <- Gnat.sub(conn, self(), "github.docs.search"),
             {:ok, _} <- Gnat.sub(conn, self(), "github.docs.stats") do
          Logger.info("[DocsSearchResponder] Subscribed to search and stats queries")
          maybe_build_index(Keyword.get(opts, :repo_path))
          {:ok, %{index: IndexBuilder.new_index(), conn: conn}}
        else
          error ->
            Logger.error("[DocsSearchResponder] Failed to subscribe: #{inspect(error)}")
            {:error, error}
        end

      error ->
        Logger.error("[DocsSearchResponder] No NATS connection: #{inspect(error)}")
        {:error, error}
    end
  end

  # No configured checkout, no build: `ingestor_repo_path` defaults to nil because
  # the service user (`bot_army`) cannot read /Users/abby/code, and a build that
  # cannot succeed is a burn on every boot. A caller that wants the index sets
  # the path.
  defp maybe_build_index(nil), do: :ok

  defp maybe_build_index(repo_path) do
    parent = self()

    Task.start(fn ->
      index =
        case IndexBuilder.build_from_repo(repo_path) do
          {:ok, index} ->
            index

          error ->
            Logger.warning(
              "[DocsSearchResponder] No index from #{repo_path} (#{inspect(error)}); " <>
                "search answers empty until one is built"
            )

            nil
        end

      send(parent, {:index_built, index})
    end)
  end

  def handle_info({:index_built, nil}, state), do: {:noreply, state}

  def handle_info({:index_built, index}, state) do
    Logger.info("[DocsSearchResponder] Index ready")
    {:noreply, %{state | index: index}}
  end

  def handle_info({:msg, msg}, state) do
    case msg.topic do
      "github.docs.search" ->
        handle_search(msg, state)

      "github.docs.stats" ->
        handle_stats(msg, state)

      _ ->
        Logger.warning("[DocsSearchResponder] Unknown topic: #{msg.topic}")
    end

    {:noreply, state}
  end

  # Private

  defp handle_search(msg, state) do
    try do
      req = Jason.decode!(msg.body)

      query = Map.get(req, "query", "")

      language =
        case Map.get(req, "language") do
          "" -> nil
          nil -> nil
          lang -> String.to_atom(lang)
        end

      limit = Map.get(req, "limit", 50)

      opts = [limit: limit]
      opts = if language, do: Keyword.put(opts, :language, language), else: opts

      {:ok, result} = IndexBuilder.search(state.index, query, opts)

      response = %{
        results: result.results,
        count: result.count,
        query: result.query
      }

      reply_json(msg.reply_to, response, state.conn)
    rescue
      e ->
        Logger.error("[DocsSearchResponder] Error handling search: #{inspect(e)}")

        error_response = %{
          error: "Search failed",
          message: inspect(e)
        }

        reply_json(msg.reply_to, error_response, state.conn)
    end
  end

  defp handle_stats(msg, state) do
    try do
      stats = IndexBuilder.statistics(state.index)

      response = %{
        total_files: stats.total_files,
        total_keywords: stats.total_keywords,
        languages: stats.languages
      }

      reply_json(msg.reply_to, response, state.conn)
    rescue
      e ->
        Logger.error("[DocsSearchResponder] Error handling stats: #{inspect(e)}")

        error_response = %{
          error: "Stats query failed",
          message: inspect(e)
        }

        reply_json(msg.reply_to, error_response, state.conn)
    end
  end

  defp reply_json(reply_to, data, conn) do
    {:ok, json} = Jason.encode(data)
    Gnat.pub(conn, reply_to, json)
  end
end
