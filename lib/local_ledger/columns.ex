defmodule LocalLedger.Columns do
  @moduledoc """
  Reads exports from banks the app does not know, using choices the visitor makes.

  A mapping, as the browser sends and saves it, uses 0-based column positions:

      %{
        "date" => 4, "description" => 10, "amount" => 7,
        "money_in" => nil,            # second amount column, for files that split them
        "category" => nil, "type" => 6,
        "positive" => "spending",     # or "money_in": what a positive amount means
        "day_first" => false,         # 31/12/2025 rather than 12/31/2025
        "kinds" => %{"AUTO PAYMENT" => "payment", "DECLINED" => "skip"}
      }
  """

  alias LocalLedger.Transaction

  @max_kinds 40

  @doc "Identifies a file layout, so a mapping can be reused for the bank's next export."
  @spec signature([String.t()]) :: String.t()
  def signature(labels), do: Enum.join(labels, "|")

  @doc "Whether the column names alone say where everything is."
  @spec recognized?([String.t()]) :: boolean()
  def recognized?(headers) do
    Enum.all?(Transaction.required_fields(), fn names -> Enum.any?(names, &(&1 in headers)) end)
  end

  @doc """
  Whether a card file seems to list purchases as positive amounts, as American
  Express does. Read the usual way they would all become refunds.
  """
  @spec reversed?([Transaction.t()]) :: boolean()
  def reversed?(transactions) do
    unexplained =
      Enum.reject(transactions, fn tx ->
        String.downcase(tx.type || "") in ~w(payment return refund adjustment)
      end)

    positive = Enum.count(unexplained, &Transaction.positive?(&1.amount))
    positive * 2 > length(unexplained)
  end

  @doc "Rewrites rows into the columns `Transaction` knows, dropping those marked skip."
  @spec apply_mapping([map()], map()) :: [map()]
  def apply_mapping(rows, mapping) do
    kinds = if is_map(mapping["kinds"]), do: mapping["kinds"], else: %{}

    for row <- rows, (kind = kinds[cell(row, mapping["type"])]) != "skip" do
      values = %{
        "date" => date(cell(row, mapping["date"]), mapping["day_first"]),
        "description" => cell(row, mapping["description"]),
        "category" => cell(row, mapping["category"]),
        "type" => if(kind == "payment", do: "Payment", else: cell(row, mapping["type"]))
      }

      %{row | values: Map.merge(values, amounts(row, mapping))}
    end
  end

  @doc "Whether a saved or submitted mapping can be used on a file with this many columns."
  @spec valid?(term(), non_neg_integer()) :: boolean()
  def valid?(mapping, count) when is_map(mapping) do
    column? = &(is_integer(&1) and &1 >= 0 and &1 < count)

    Enum.all?(~w(date description amount), &column?.(mapping[&1])) and
      Enum.all?(~w(money_in category type), &(mapping[&1] == nil or column?.(mapping[&1])))
  end

  def valid?(_, _), do: false

  @doc "What the column picker shows: names, sample rows, repeated values and a first guess."
  @spec preview([String.t()], [map()], map() | nil) :: map()
  def preview(labels, rows, mapping) do
    columns = rows |> Enum.map(& &1.raw) |> Enum.zip_with(& &1)

    kinds =
      for {values, index} <- Enum.with_index(columns),
          distinct =
            values |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "")) |> Enum.uniq(),
          length(distinct) in 2..@max_kinds,
          into: %{},
          do: {index, distinct}

    %{
      signature: signature(labels),
      labels: labels,
      sample: rows |> Enum.take(5) |> Enum.map(& &1.raw),
      kinds: kinds,
      mapping: mapping || guess(labels, columns, kinds)
    }
  end

  # --- Private helpers ---

  defp cell(row, index) when is_integer(index), do: row.raw |> Enum.at(index, "") |> String.trim()
  defp cell(_row, _index), do: ""

  defp amounts(row, %{"money_in" => money_in} = mapping) when is_integer(money_in),
    do: %{"withdrawal" => cell(row, mapping["amount"]), "deposit" => cell(row, money_in)}

  defp amounts(row, mapping) do
    amount = Transaction.normalize_amount(cell(row, mapping["amount"]))
    %{"amount" => if(mapping["positive"] == "spending", do: negate(amount), else: amount)}
  end

  defp negate(""), do: ""
  defp negate("-" <> amount), do: amount
  defp negate(amount), do: "-" <> String.trim_leading(amount, "+")

  defp date(value, true),
    do: String.replace(value, ~r/\A(\d{1,2})([\/.\-])(\d{1,2})(?=[\/.\-]\d)/, "\\3\\2\\1")

  defp date(value, _), do: value

  defp guess(labels, columns, kinds) do
    share = fn index, pattern ->
      values = columns |> Enum.at(index, []) |> Enum.reject(&(String.trim(&1) == ""))
      if values == [], do: 0, else: Enum.count(values, &(&1 =~ pattern)) / length(values)
    end

    indexes = Enum.to_list(0..(length(labels) - 1)//1)

    named = fn pattern, among ->
      Enum.find(among, &(Enum.at(labels, &1) =~ pattern))
    end

    dates =
      Enum.filter(indexes, &(share.(&1, ~r/\A\s*\d{1,4}[\/.\-]\d{1,2}[\/.\-]\d{1,4}/) > 0.8))

    rest = indexes -- dates

    money =
      Enum.filter(rest, &(share.(&1, ~r/\A\s*[-+(]?\s*\$?\s*[-+]?[\d,]*\.\d\d\)?\s*\z/) > 0.8))

    text = rest -- money

    amount = named.(~r/amount|debit|withdraw|paid out|money out/i, money) || List.first(money)

    description =
      named.(~r/merchant|payee/i, text) || named.(~r/description|details|name|memo/i, text) ||
        Enum.max_by(text, &longest(Enum.at(columns, &1)), fn -> nil end)

    type =
      Enum.find(Map.keys(kinds) -- [description], fn index ->
        Enum.any?(kinds[index], &(&1 =~ ~r/payment/i))
      end)

    split = amount && Enum.at(labels, amount) =~ ~r/debit|withdraw|paid out|money out/i

    %{
      "date" => named.(~r/post/i, dates) || List.first(dates),
      "description" => description,
      "amount" => amount,
      "money_in" =>
        if(split, do: named.(~r/credit|deposit|paid in|money in/i, indexes -- [amount])),
      "category" => named.(~r/category/i, text -- [description, type]),
      "type" => type,
      "positive" =>
        if(amount && share.(amount, ~r/\A[^-(]*\z/) > 0.5, do: "spending", else: "money_in"),
      # Only a first number above 12 proves the day comes first.
      "day_first" =>
        Enum.any?(dates, &(share.(&1, ~r/\A\s*(1[3-9]|2\d|3[01])[\/.\-]\d{1,2}[\/.\-]\d/) > 0)),
      "kinds" =>
        if type do
          for value <- kinds[type], kind = guess_kind(value), into: %{}, do: {value, kind}
        else
          %{}
        end
    }
  end

  defp longest(values), do: values |> Enum.map(&String.length/1) |> Enum.sum()

  defp guess_kind(value) do
    cond do
      value =~ ~r/authori[sz]ation|verification|declined|pending|void/i -> "skip"
      value =~ ~r/payment/i -> "payment"
      true -> nil
    end
  end
end
