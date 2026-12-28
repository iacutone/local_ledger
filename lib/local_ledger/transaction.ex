defmodule LocalLedger.Transaction do
  @moduledoc """
  Normalized representation of one bank export row.
  """

  defstruct [
    :row_number,
    :post_date,
    :transaction_date,
    :description,
    :category,
    :type,
    :amount
  ]

  @type t :: %__MODULE__{
          row_number: pos_integer(),
          post_date: String.t(),
          transaction_date: String.t(),
          description: String.t(),
          category: String.t() | nil,
          type: String.t() | nil,
          amount: String.t()
        }

  @date_fields ["post_date", "posted_date", "posting_date", "transaction_date", "date"]
  @description_fields ["description", "merchant", "payee", "memo"]
  @amount_fields ["amount", "withdrawal", "debit", "deposit", "credit"]

  @doc "Column names for the date, description and amount. A file needs one of each."
  def required_fields, do: [@date_fields, @description_fields, @amount_fields]

  @spec from_row(%{row_number: pos_integer(), values: map()}) ::
          {:ok, t()} | {:error, String.t()}
  def from_row(%{row_number: row_number, values: values}) do
    post_date = first_value(values, @date_fields)

    transaction_date =
      first_value(values, ["transaction_date", "date", "post_date", "posted_date", "posting_date"])

    post_date = normalize_date(post_date)
    transaction_date = normalize_date(transaction_date)
    description = single_line(first_value(values, @description_fields))
    amount = normalize_amount(amount_value(values))

    cond do
      post_date == "" ->
        {:error, "CSV row #{row_number} has no transaction date."}

      description == "" ->
        {:error, "CSV row #{row_number} has no merchant description."}

      amount == "" ->
        {:error, "CSV row #{row_number} has no amount."}

      not (valid_date?(post_date) and valid_date?(transaction_date)) ->
        {:error, "CSV row #{row_number} has an unrecognized date."}

      not Regex.match?(~r/\A[-+]?(\d+\.?\d*|\.\d+)\z/, amount) ->
        {:error, "CSV row #{row_number} has an invalid amount."}

      true ->
        {:ok,
         %__MODULE__{
           row_number: row_number,
           post_date: post_date,
           transaction_date: transaction_date,
           description: description,
           category:
             nil_if_blank(single_line(first_value(values, ["category", "bank_category"]))),
           type: nil_if_blank(single_line(first_value(values, ["type"]))),
           amount: amount
         }}
    end
  end

  @doc """
  Returns :payment, :refund, or :expense based on transaction type and amount sign.

  - type "payment" (case-insensitive) → :payment
  - type in ["return", "refund"] → :refund
  - type "adjustment" → :refund when positive, :expense when negative (a charge)
  - positive amount WITH a type column → :refund (credit card credit)
  - positive amount WITHOUT a type column → :expense (checking deposit, treat as income/expense)
  - otherwise → :expense
  """
  @spec kind(t()) :: :payment | :refund | :expense
  def kind(%__MODULE__{type: type, amount: amount}) do
    type_down = String.downcase(String.trim(to_string(type || "")))

    cond do
      type_down == "payment" -> :payment
      type_down in ["return", "refund"] -> :refund
      # Only treat positive amounts as refunds when a type column is present —
      # checking CSVs have no type column and use positive amounts for deposits
      is_binary(type) and positive?(amount) -> :refund
      true -> :expense
    end
  end

  @spec positive?(String.t()) :: boolean()
  def positive?(amount), do: not String.starts_with?(String.trim(amount), "-")

  # --- Private helpers ---

  defp amount_value(values) do
    case first_value(values, ["amount"]) do
      "" ->
        # Investor/bank checking format: Withdrawal (debit) and Deposit (credit)
        case nonzero_value(values, ["withdrawal", "debit"]) do
          "" ->
            case first_value(values, ["deposit", "credit"]) do
              "" -> ""
              deposit -> deposit
            end

          withdrawal ->
            negate_if_positive(withdrawal)
        end

      amount ->
        amount
    end
  end

  # Some banks fill the unused debit/credit column with 0.00 instead of a blank.
  defp nonzero_value(values, keys) do
    value = first_value(values, keys)
    if value =~ ~r/\A[$\s]*0*\.?0*\z/, do: "", else: value
  end

  defp negate_if_positive("-" <> _ = amount), do: amount
  defp negate_if_positive(amount), do: "-" <> amount

  defp normalize_date(value) when is_binary(value) do
    # Some banks add the time: "3/30/2022 6:00" or "2022-03-30T06:00:00Z"
    value = value |> String.trim() |> String.replace(~r/(?<=\d)[ T]\d{1,2}:\d\d.*\z/, "")

    case Regex.run(~r/\A(\d{1,2})[\/.\-](\d{1,2})[\/.\-](\d{4}|\d{2})\z/, value) do
      [_, month, day, year] ->
        year = if String.length(year) == 2, do: "20" <> year, else: year
        "#{year}-#{String.pad_leading(month, 2, "0")}-#{String.pad_leading(day, 2, "0")}"

      _ ->
        String.replace(value, "/", "-")
    end
  end

  defp valid_date?(value), do: match?({:ok, _}, Date.from_iso8601(value))

  # Quoted CSV fields may span lines; a line break would corrupt the journal.
  # Chase also escapes HTML ("BARNES &amp; NOBLE"), whose ";" ledger reads as a comment.
  defp single_line(value) do
    value
    |> String.replace(["&amp;", "&lt;", "&gt;", "&quot;", "&#39;"], fn
      "&amp;" -> "&"
      "&lt;" -> "<"
      "&gt;" -> ">"
      "&quot;" -> "\""
      "&#39;" -> "'"
    end)
    |> String.replace(~r/[\s[:cntrl:]]+/u, " ")
  end

  @doc "Strips currency symbols and commas, and turns (5.00) into -5.00."
  def normalize_amount(value) do
    value
    |> String.trim()
    |> String.replace(~r/[$,\s]/, "")
    |> parentheses_to_negative()
  end

  defp parentheses_to_negative("(" <> rest) do
    case String.trim_trailing(rest, ")") do
      stripped when stripped != rest -> "-" <> stripped
      _ -> rest
    end
  end

  defp parentheses_to_negative(value), do: value

  defp first_value(values, keys) do
    Enum.find_value(keys, "", fn key ->
      case Map.get(values, key) do
        value when is_binary(value) ->
          trimmed = String.trim(value)
          if trimmed == "", do: nil, else: trimmed

        _ ->
          nil
      end
    end)
  end

  defp nil_if_blank(""), do: nil
  defp nil_if_blank(value), do: value
end
