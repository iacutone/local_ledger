defmodule LocalLedger.BatchSocket do
  @moduledoc """
  One visitor's session: `process` a CSV, send back guesses to review, then
  `finish` with their corrections. They can finish again after more changes.

  The review is sent in parts, so checking can start before the model is done:
  `review` lists every merchant, `guess` fills in one, and `review_done` means
  `finish` will be accepted.
  """
  @behaviour :cowboy_websocket

  require Logger

  alias LocalLedger.{Classifier, LedgerCli, Processor}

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
    {:reply, {:text, JSON.encode!(%{type: "review_done"})}, %{state | result: result}}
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
    on_start = fn result ->
      review = %{type: "review", accounts: Classifier.account_names()}
      send(ws_pid, {:send, Map.merge(Processor.review(result), review)})
    end

    on_guess = fn group ->
      guess = Map.take(group, [:id, :account, :source, :confidence])
      send(ws_pid, {:send, Map.put(guess, :type, "guess")})
    end

    options = [
      on_start: on_start,
      on_guess: on_guess,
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
            log_crash(e, __STACKTRACE__)

            message =
              "Something went wrong on the server. Please try again. " <>
                "If it keeps happening, see Help at the bottom of the page."

            send(ws_pid, {:send, %{type: "error", message: message}})
        end
      end)

    %{state | worker_pid: pid}
  end

  # Say what failed and where, but never the exception's message or the arguments:
  # both can hold parts of someone's statement.
  defp log_crash(exception, stacktrace) do
    places =
      Enum.map(stacktrace, fn
        {module, function, args, location} when is_list(args) ->
          {module, function, length(args), Keyword.take(location, [:file, :line])}

        {module, function, arity, location} ->
          {module, function, arity, Keyword.take(location, [:file, :line])}

        {function, args, location} ->
          arity = if is_list(args), do: length(args), else: args
          {function, arity, Keyword.take(location, [:file, :line])}
      end)

    Logger.error(
      "Processing crashed: #{inspect(exception.__struct__)}\n" <>
        Exception.format_stacktrace(places)
    )
  end

  # Without this, a worker outlives its closed socket.
  defp stop_worker(%{worker_pid: pid}) when is_pid(pid), do: Process.exit(pid, :shutdown)
  defp stop_worker(_state), do: true
end
