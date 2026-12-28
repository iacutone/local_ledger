defmodule LocalLedger.LedgerFormatter do
  @moduledoc """
  Builds ledger-cli journal entries from categorized transactions.

      2025-01-03\\t2025-01-02; Description; Category; Type\\t;
      \\t; Checked: yes
      \\tExpenses:SubAccount
      \\tLiabilities:Credit Card 1234\\t\\t\\t$-5.25

  `Checked` marks a category a person confirmed. scripts/build_eval_set.py
  trains only on those, so the model never learns from its own guesses.
  """

  alias LocalLedger.{Statement, Transaction}

  @type item :: %{tx: Transaction.t(), account: String.t(), checked: boolean()}

  @doc "Formats the journal, oldest first."
  @spec format([item()], Statement.t()) :: String.t()
  def format(items, statement) do
    items
    |> Enum.sort_by(& &1.tx.post_date)
    |> Enum.map_join("\n\n", &format_entry(&1, statement))
  end

  defp format_entry(%{tx: tx, account: account, checked: checked}, statement) do
    [
      entry_header(tx),
      if(checked, do: "\t; Checked: yes"),
      "\t#{account}",
      "\t#{statement.account}\t\t\t#{format_amount(statement_amount(tx, statement))}"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  # Some card exports list payments and refunds without a sign. Both reduce the debt.
  defp statement_amount(tx, %{type: :card}) do
    if Transaction.kind(tx) in [:payment, :refund],
      do: String.trim_leading(tx.amount, "-"),
      else: tx.amount
  end

  defp statement_amount(tx, _statement), do: tx.amount

  # ledger wants $-5.25, not -$5.25.
  defp format_amount(amount), do: "$" <> String.trim_leading(amount, "+")

  @doc """
  Validates a user-supplied account name.

  The name is written verbatim into a journal that ledger then parses, so a line
  break or comment marker would let it inject directives such as `include`.
  """
  @spec clean_account(term()) :: {:ok, String.t()} | :error
  def clean_account(account) when is_binary(account) do
    account = account |> String.replace(~r/\s+/u, " ") |> String.trim()
    if account =~ ~r/\A[\p{L}\p{N}][^;[:cntrl:]]*\z/u, do: {:ok, account}, else: :error
  end

  def clean_account(_), do: :error

  defp entry_header(tx) do
    comment =
      [tx.transaction_date, tx.description, tx.category, tx.type]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join("; ")

    "#{tx.post_date}\t#{comment}\t;"
  end
end
