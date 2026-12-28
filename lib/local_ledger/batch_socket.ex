defmodule LocalLedger.BatchSocket do
  @moduledoc """
  One visitor's session: `process` a CSV, send back guesses to review, then
  `finish` with their corrections. They can finish again after more changes.
  """
  @behaviour :cowboy_websocket

  alias LocalLedger.{JevClient, LedgerCli, Processor}

  def init(req, state) do
    {:cowboy_websocket, req, state, %{idle_timeout: 600_000}}
  end

  def websocket_init(_state) do
    :timer.send_interval(30_000, self(), :ping)
    {:ok, %{result: nil, filename: nil, worker_pid: nil}}
  end

  # --- Incoming messages ---

  def websocket_handle({:text, msg}, state) do
    case JSON.decode(msg) do
      {:ok, %{"action" => "process", "csv_content" => csv} = payload} when is_binary(csv) ->
        filename = if is_binary(payload["filename"]), do: payload["filename"]
        state = start_worker(state, &classify(&1, csv, filename, payload))
        {:ok, %{state | result: nil, filename: filename}}

      {:ok, %{"action" => "finish"} = choices} when state.result != nil ->
        {:ok, start_worker(state, &finish(&1, state.result, choices, state.filename))}

      _ ->
        {:ok, state}
    end
  end

  def websocket_handle(_frame, state) do
    {:ok, state}
  end

  # --- Outgoing messages ---

  def websocket_info({:classified, result}, state) do
    message =
      Map.merge(Processor.review(result), %{type: "review", accounts: JevClient.account_names()})

    {:reply, {:text, JSON.encode!(message)}, %{state | result: result}}
  end

  def websocket_info({:send, message}, state) do
    {:reply, {:text, JSON.encode!(message)}, state}
  end

  def websocket_info(:ping, state) do
    {:reply, :ping, state}
  end

  def websocket_info(_info, state) do
    {:ok, state}
  end

  def terminate(_reason, _req, state) do
    stop_worker(state)
    :ok
  end

  # --- Work, run outside the socket process so it can keep answering ---

  defp classify(ws_pid, csv, filename, payload) do
    progress = fn current, total ->
      send(ws_pid, {:send, %{type: "progress", current: current, total: total}})
    end

    options = [
      progress: progress,
      memory: payload["memory"],
      statement: payload["statement"],
      columns: payload["columns"],
      pick: payload["pick"]
    ]

    case Processor.classify(csv, filename, options) do
      {:ok, result} ->
        send(ws_pid, {:classified, result})

      {:columns, preview, reason} ->
        send(ws_pid, {:send, Map.merge(preview, %{type: "columns", reason: reason})})

      {:error, message} ->
        send(ws_pid, {:send, %{type: "error", message: message}})
    end
  end

  defp finish(ws_pid, result, choices, filename) do
    message =
      case Processor.journal(result, choices) do
        {:ok, journal} ->
          download = LedgerCli.download_name(filename, result.statement.type)
          message = %{journal: journal, download: download}

          case LedgerCli.reports(journal) do
            {:ok, reports} -> Map.merge(message, %{type: "report", balance: reports.balance})
            {:error, error} -> Map.merge(message, %{type: "report_error", message: error})
          end

        {:error, {:invalid, ids}} ->
          %{type: "invalid_accounts", ids: ids}

        {:error, message} ->
          %{type: "report_error", message: message, journal: ""}
      end

    send(ws_pid, {:send, message})
  end

  defp start_worker(state, work) do
    stop_worker(state)
    ws_pid = self()

    {:ok, pid} =
      Task.start(fn ->
        try do
          work.(ws_pid)
        rescue
          e ->
            message = "An error occurred: #{Exception.message(e)}"
            send(ws_pid, {:send, %{type: "error", message: message}})
        end
      end)

    %{state | worker_pid: pid}
  end

  # Without this, a worker outlives its closed socket.
  defp stop_worker(%{worker_pid: pid}) when is_pid(pid), do: Process.exit(pid, :shutdown)
  defp stop_worker(_state), do: true
end
