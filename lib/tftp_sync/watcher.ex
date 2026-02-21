defmodule TftpSync.Watcher do
  use GenServer
  require Logger

  @file_cache :tftp_sync_file_cache

  def start_link(_args) do
    GenServer.start_link(__MODULE__, %{}, name: __MODULE__)
  end

  @impl true
  def init(_state) do
    source_dir = Application.fetch_env!(:tftp_sync, :source_dir)
    api_url = Application.fetch_env!(:tftp_sync, :api_url)

    opts = %{
      no_delete_remote: Application.get_env(:tftp_sync, :no_delete_remote, false),
      dry_run: Application.get_env(:tftp_sync, :dry_run, false)
    }

    abs_source_dir = Path.expand(source_dir)

    # ETS cache of {path, {mtime, size}} to skip unchanged files
    :ets.new(@file_cache, [:named_table, :set, :public])

    {:ok, watcher_pid} = FileSystem.start_link(dirs: [abs_source_dir])
    FileSystem.subscribe(watcher_pid)

    # Run initial sync on startup (populates the cache)
    Logger.info("starting initial sync of #{abs_source_dir} to #{api_url}")
    _ = TftpSync.run_once(abs_source_dir, api_url, opts, &cache_file_stat/1)

    # schedule a daily full resync as a safety net for missed events
    schedule_resync()

    {:ok,
     %{
       source_dir: abs_source_dir,
       api_url: api_url,
       watcher_pid: watcher_pid,
       opts: opts
     }}
  end

  @impl true
  def handle_info({:file_event, _watcher_pid, {path, events}}, %{source_dir: source_dir, api_url: api_url, opts: opts} = state) do
    rel_path = Path.relative_to(path, source_dir)

    cond do
      String.starts_with?(Path.basename(rel_path), ".") ->
        :ok

      Enum.any?(events, &(&1 in [:removed, :deleted])) ->
        :ets.delete(@file_cache, path)

        unless Map.get(opts, :no_delete_remote, false) do
          _ = TftpSync.delete_remote(api_url, rel_path, opts)
        end

      File.regular?(path) ->
        if file_changed?(path) do
          _ = TftpSync.sync_file(source_dir, api_url, rel_path, opts)
          cache_file_stat(path)
        end

      true ->
        :ok
    end

    {:noreply, state}
  end

  @impl true
  def handle_info(:resync, %{source_dir: source_dir, api_url: api_url, opts: opts} = state) do
    Logger.info("running scheduled full resync")

    _ = TftpSync.run_once(source_dir, api_url, opts, &cache_file_stat/1)

    schedule_resync()

    {:noreply, state}
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  defp schedule_resync do
    # 24 hours in milliseconds
    :timer.send_after(86_400_000, :resync)
  end

  defp file_changed?(path) do
    case File.stat(path) do
      {:ok, %{mtime: mtime, size: size}} ->
        case :ets.lookup(@file_cache, path) do
          [{^path, {^mtime, ^size}}] -> false
          _ -> true
        end

      {:error, _} ->
        true
    end
  end

  @doc false
  def cache_file_stat(path) do
    case File.stat(path) do
      {:ok, %{mtime: mtime, size: size}} ->
        :ets.insert(@file_cache, {path, {mtime, size}})

      {:error, _} ->
        :ok
    end
  end
end
