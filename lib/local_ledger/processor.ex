defmodule LocalLedger.Processor do
  @moduledoc """
  The CSV → guess → review → journal pipeline.

    1. `classify/3` parses the CSV and guesses an account for every merchant,
       reporting each guess as it is made so the user can start checking
    2. `review/1` lists the merchants, least certain first
    3. `journal/2` applies the user's choices and formats the journal

  Nothing here is stored: the result lives in the visitor's socket until it closes.
  """

  alias LocalLedger.{Classifier, Columns, CsvParser, LedgerFormatter, Statement, Transaction}

  @fallback_account "Expenses:Miscellaneous"

  @type group :: %{
          id: non_neg_integer(),
          merchant: String.t(),
          txs: [Transaction.t()],
          account: String.t() | nil,
          source: :saved | :guess | :failed | :pending,
          confidence: float()
        }
  @type result :: %{
          statement: Statement.t(),
          groups: [group()],
          payments: [Transaction.t()],
          signature: String.t()
        }

  @doc """
  Guesses an account for every merchant.

  Options:
    on_start:  fn(result) -> any, called once the file is read. Merchants the
               model still has to guess have the source `:pending`
    on_guess:  fn(group) -> any, called as each of those is guessed, in order
    memory:    %{merchant => account}, the visitor's earlier choices from their browser
    statement: "card" or "checking", when the visitor corrects the detected type
    columns:   %{signature => mapping}, layouts the visitor has explained; see `Columns`
    pick:      true to ask about the columns even if they look familiar

  `{:columns, preview, reason}` asks the visitor which column is which.
  """
  @spec classify(String.t(), String.t() | nil, keyword()) ::
          {:ok, result()} | {:columns, map(), String.t()} | {:error, String.t()}
  def classify(csv_content, filename, opts \\ []) do
    on_start = Keyword.get(opts, :on_start, fn _result -> :ok end)
    on_guess = Keyword.get(opts, :on_guess, fn _group -> :ok end)
    memory = opts |> Keyword.get(:memory) |> clean_memory()

    with {:ok, file} <- CsvParser.parse(csv_content),
         {:ok, statement, transactions} <- read(file, filename, opts) do
      {payments, spending} =
        Enum.split_with(transactions, &(Statement.route(statement, &1) == :payment))

      # Keep the file's order, which group_by alone would lose.
      by_merchant = Enum.group_by(spending, &Statement.merchant(statement, &1))
      merchants = spending |> Enum.map(&Statement.merchant(statement, &1)) |> Enum.uniq()

      groups =
        for {merchant, id} <- Enum.with_index(merchants) do
          txs = by_merchant[merchant]

          statement
          |> known(merchant, hd(txs), memory)
          |> Map.merge(%{id: id, merchant: merchant, txs: txs})
        end

      result = %{
        statement: statement,
        groups: groups,
        payments: payments,
        signature: Columns.signature(file.labels)
      }

      on_start.(result)
      {:ok, %{result | groups: guess_pending(groups, on_guess)}}
    end
  end

  @doc "What the review screen needs, least certain merchants first."
  @spec review(result()) :: map()
  def review(%{statement: statement, groups: groups, payments: payments} = result) do
    rows =
      groups
      |> Enum.sort_by(&{&1.source == :saved, &1.confidence, &1.id})
      |> Enum.map(fn group ->
        %{
          id: group.id,
          merchant: group.merchant,
          bank_category: hd(group.txs).category,
          transactions: Enum.map(group.txs, &summary/1),
          account: group.account,
          source: group.source,
          confidence: group.confidence
        }
      end)

    %{
      rows: rows,
      payments: Enum.map(payments, &summary/1),
      statement: Map.from_struct(statement),
      signature: result.signature
    }
  end

  @doc """
  Formats the journal from the user's choices, all optional:

    "accounts"          %{group id => account}; others keep their guess
    "checked"           ids of groups the user confirmed
    "skip"              ids of transactions to leave out, as given by `review/1`
    "statement_account", "payment_account"

  `{:error, {:invalid, ids}}` lists what has an unusable account name.
  """
  @spec journal(result(), map()) ::
          {:ok, String.t()} | {:error, {:invalid, [String.t()]} | String.t()}
  def journal(%{statement: statement, groups: groups, payments: payments}, choices) do
    accounts = map(choices["accounts"])
    checked = MapSet.new(list(choices["checked"]), &to_string/1)
    skip = MapSet.new(list(choices["skip"]))

    names =
      groups
      |> Map.new(&{to_string(&1.id), Map.get(accounts, to_string(&1.id), &1.account)})
      |> Map.put("statement_account", choices["statement_account"] || statement.account)
      |> Map.put("payment_account", choices["payment_account"] || statement.payment_account)
      |> Map.new(fn {id, name} -> {id, LedgerFormatter.clean_account(name)} end)

    case for {id, :error} <- names, do: id do
      [] ->
        names = Map.new(names, fn {id, {:ok, name}} -> {id, name} end)

        spending =
          for group <- groups, tx <- group.txs do
            id = to_string(group.id)
            %{tx: tx, account: names[id], checked: id in checked}
          end

        paid =
          for tx <- payments, do: %{tx: tx, account: names["payment_account"], checked: false}

        case Enum.reject(spending ++ paid, &(&1.tx.row_number in skip)) do
          [] ->
            {:error, "Every transaction was left out, so there is no journal to create."}

          items ->
            {:ok,
             LedgerFormatter.format(items, %{statement | account: names["statement_account"]})}
        end

      invalid ->
        {:error, {:invalid, invalid}}
    end
  end

  # --- Private helpers ---

  defp read(file, filename, opts) do
    statement = Statement.detect(file.headers, filename, opts[:statement])
    saved = map(opts[:columns])[Columns.signature(file.labels)]
    mapping = if Columns.valid?(saved, length(file.labels)), do: saved
    ask = &{:columns, Columns.preview(file.labels, file.rows, mapping), &1}

    cond do
      length(file.labels) < 3 ->
        {:error,
         "This does not look like a statement with its columns separated by commas or tabs."}

      file.rows == [] ->
        {:error, "The CSV file has no transactions."}

      opts[:pick] == true ->
        ask.("")

      mapping == nil and not Columns.recognized?(file.headers) ->
        ask.("This file's columns are new to me.")

      true ->
        rows = if mapping, do: Columns.apply_mapping(file.rows, mapping), else: file.rows

        case normalize_rows(rows) do
          {:error, message} ->
            ask.(message)

          {:ok, []} ->
            ask.("Every row is being skipped.")

          {:ok, transactions} ->
            if mapping == nil and statement.type == :card and Columns.reversed?(transactions),
              do: ask.("Most amounts in this file are positive. Are those purchases?"),
              else: {:ok, statement, transactions}
        end
    end
  end

  # What can be told without the model.
  defp known(statement, merchant, tx, memory) do
    case {memory[merchant], Statement.route(statement, tx)} do
      {saved, _} when saved != nil -> %{account: saved, source: :saved, confidence: 1.0}
      {nil, {:guess, account}} -> %{account: account, source: :guess, confidence: 0.5}
      {nil, :classify} -> %{account: nil, source: :pending, confidence: 0.0}
    end
  end

  defp guess_pending(groups, on_guess) do
    {groups, _reachable} =
      Enum.map_reduce(groups, true, fn
        %{source: :pending} = group, reachable ->
          {guess, reachable} = guess(hd(group.txs), reachable)
          group = Map.merge(group, guess)
          on_guess.(group)
          {group, reachable}

        group, reachable ->
          {group, reachable}
      end)

    groups
  end

  # Once the classifier is unreachable, do not wait for a timeout on every merchant.
  defp guess(_tx, false), do: {failed(), false}

  defp guess(tx, true) do
    case Classifier.classify(tx) do
      {:ok, answer} -> {Map.put(answer, :source, :guess), true}
      {:error, reason} -> {failed(), reason != :unreachable}
    end
  end

  defp failed, do: %{account: @fallback_account, source: :failed, confidence: 0.0}

  defp summary(tx) do
    %{id: tx.row_number, date: tx.post_date, amount: tx.amount, description: tx.description}
  end

  # Memory comes from the browser, so treat it as untrusted input. Choices saved
  # under a full description still count, but the merchant's own entry wins.
  defp clean_memory(memory) do
    cleaned =
      for {name, account} <- map(memory),
          {:ok, account} <- [LedgerFormatter.clean_account(account)] do
        {name |> String.trim() |> String.upcase(), account}
      end

    cleaned
    |> Map.new(fn {name, account} -> {memory_key(name), account} end)
    |> Map.merge(
      for {name, account} <- cleaned, memory_key(name) == name, into: %{}, do: {name, account}
    )
  end

  defp memory_key(name) do
    case String.split(name, ~r/ \(DEPOSIT\)\z/) do
      [description, ""] -> Statement.merchant_key(description) <> " (deposit)"
      _ -> Statement.merchant_key(name)
    end
  end

  defp map(value), do: if(is_map(value), do: value, else: %{})
  defp list(value), do: if(is_list(value), do: value, else: [])

  defp normalize_rows(rows) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, acc} ->
      case Transaction.from_row(row) do
        {:ok, tx} -> {:cont, {:ok, [tx | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, txs} -> {:ok, Enum.reverse(txs)}
      error -> error
    end
  end
end
