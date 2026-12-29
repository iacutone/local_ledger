defmodule LocalLedger.CsvParser do
  @moduledoc """
  Parses CSV and TSV bank exports into normalized row maps.

  Supports comma-separated and tab-separated files. Headers are normalized
  to lowercase snake_case. Row numbers count the file's rows from 1, header included.
  """

  NimbleCSV.define(LocalLedger.CsvParser.Comma, separator: ",", escape: "\"")
  NimbleCSV.define(LocalLedger.CsvParser.Tab, separator: "\t", escape: "\"")

  @type row :: %{
          row_number: pos_integer(),
          values: %{String.t() => String.t()},
          raw: [String.t()]
        }

  @spec parse(String.t()) ::
          {:ok, %{headers: [String.t()], labels: [String.t()], rows: [row()]}}
          | {:error, String.t()}
  def parse(content) when is_binary(content) do
    # Strip UTF-8 BOM if present
    content = String.trim_leading(content, "\uFEFF")

    with {:ok, header_line} <- header_line(content),
         parser <- parser_for(header_line),
         rows <- parser.parse_string(content, skip_headers: false),
         {:ok, [{header_row, _} | data_rows]} <- table_rows(rows),
         labels = labels(header_row),
         headers = normalize_headers(labels),
         {:ok, parsed_rows} <- build_rows(headers, data_rows) do
      {:ok, %{headers: headers, labels: labels, rows: parsed_rows}}
    else
      {:error, message} -> {:error, message}
      _ -> {:error, "The CSV file could not be parsed."}
    end
  rescue
    error in NimbleCSV.ParseError ->
      {:error, "Invalid CSV: #{Exception.message(error)}"}
  end

  def parse(_), do: {:error, "CSV content must be text."}

  # --- Private helpers ---

  # Schwab puts a title above the column names, so look for the line that has them.
  defp header_line(content) do
    lines = content |> String.split(~r/\r\n|\n|\r/) |> Enum.reject(&(String.trim(&1) == ""))

    case Enum.find(
           Enum.take(lines, 10),
           hd(lines ++ [nil]),
           &header?(String.split(&1, [",", "\t"]))
         ) do
      nil -> {:error, "The CSV file is empty."}
      line -> {:ok, line}
    end
  end

  defp header?(fields) do
    names = Enum.map(fields, &normalize_header/1)

    Enum.any?(names, &(&1 =~ ~r/\A(\w+_)?date\z/)) and
      Enum.any?(names, &(&1 in ~w(amount debit credit withdrawal deposit)))
  end

  defp parser_for(header_line) do
    if String.contains?(header_line, "\t"),
      do: LocalLedger.CsvParser.Tab,
      else: LocalLedger.CsvParser.Comma
  end

  # Numbers rows as they appear in the file, then drops blanks, anything above
  # the column names, repeated column names, and one-cell notes such as
  # "Posted Transactions".
  defp table_rows(rows) do
    rows =
      rows
      |> Enum.with_index(1)
      |> Enum.reject(fn {row, _} -> filled(row) == [] or note?(row) end)

    start =
      Enum.find_index(rows, fn {row, _} -> header?(row) end) ||
        Enum.find_index(rows, fn {row, _} -> length(filled(row)) > 2 end) || 0

    case Enum.drop(rows, start) do
      [] ->
        {:error, "The CSV file is empty."}

      [{first, _} = header | data] ->
        if Enum.any?(first, &date?/1),
          # No column names at all, as in Wells Fargo exports.
          do: {:ok, [{Enum.map(first, fn _ -> "" end), 0}, header | data]},
          else: {:ok, [header | drop_repeats(first, data)]}
    end
  end

  # Some exports list the same transactions again under a second heading, such as
  # BlockFi's "Unbilled Transactions". Keep each one once. Repeats inside one
  # section stay: two identical purchases on a day are both real.
  defp drop_repeats(header, data) do
    {sections, _} =
      Enum.map_reduce(data, 1, fn {row, _} = numbered, section ->
        if shared(header, row) >= 3,
          do: {{:heading, row}, section + 1},
          else: {{section, numbered}, section}
      end)

    width =
      for({:heading, row} <- sections, do: shared(header, row))
      |> Enum.min(fn -> length(header) end)

    first = for {1, {row, _}} <- sections, do: row
    id = Enum.find_index(Enum.take(header, width), &(&1 =~ ~r/\b(id|reference)\b/i))
    ids = if id, do: Enum.map(first, &Enum.at(&1, id, ""))
    # Only a column that never repeats identifies a transaction.
    unique? = id != nil and "" not in ids and length(Enum.uniq(ids)) == length(ids)
    key = if unique?, do: &Enum.at(&1, id, ""), else: &Enum.take(&1, width)
    seen = MapSet.new(first, key)

    for {section, {row, _} = numbered} when is_integer(section) <- sections,
        section == 1 or key.(row) not in seen,
        do: numbered
  end

  # How many leading column names two headings have in common.
  defp shared(header, row) do
    header
    |> Enum.zip(row)
    |> Enum.take_while(fn {a, b} -> String.trim(a) == String.trim(b) and String.trim(a) != "" end)
    |> length()
  end

  defp filled(row), do: Enum.reject(row, &(String.trim(&1) == ""))

  defp note?(row) do
    case filled(row) do
      [text] -> not (text =~ ~r/\A\W*\d/)
      _ -> false
    end
  end

  defp date?(text), do: text =~ ~r/\A\s*\d{1,4}[\/.\-]\d{1,2}[\/.\-]\d{1,4}\b/

  # Names to show people: "Column 3" when the file gives none.
  defp labels(header_row) do
    trimmed =
      if filled(header_row) == [], do: header_row, else: drop_trailing_blanks(header_row)

    trimmed
    |> Enum.with_index(1)
    |> Enum.map(fn {name, number} ->
      case String.trim(name) do
        "" -> "Column #{number}"
        name -> :binary.copy(name)
      end
    end)
  end

  # Names to look up. A repeated name keeps its first column.
  defp normalize_headers(labels) do
    {headers, _} =
      Enum.map_reduce(labels, %{}, fn label, seen ->
        name = normalize_header(label)
        count = Map.get(seen, name, 0) + 1
        {if(count == 1, do: name, else: "#{name}_#{count}"), Map.put(seen, name, count)}
      end)

    headers
  end

  defp normalize_header(header) do
    header
    |> :binary.copy()
    |> String.trim()
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/u, "_")
    |> String.trim("_")
  end

  defp drop_trailing_blanks(fields) do
    fields |> Enum.reverse() |> Enum.drop_while(&(String.trim(&1) == "")) |> Enum.reverse()
  end

  # Chase checking exports end each data row with a comma the header lacks.
  defp trim_extra_blanks(row, count) do
    {fields, extra} = Enum.split(row, count)
    if Enum.all?(extra, &(String.trim(&1) == "")), do: fields, else: row
  end

  defp build_rows(headers, rows) do
    rows
    |> Enum.reduce_while({:ok, []}, fn {row, row_number}, {:ok, acc} ->
      row = trim_extra_blanks(row, length(headers))

      if length(row) != length(headers) do
        {:halt,
         {:error, "CSV row #{row_number} has #{length(row)} fields; expected #{length(headers)}."}}
      else
        copied = Enum.map(row, &:binary.copy/1)
        values = Map.new(Enum.zip(headers, copied))
        {:cont, {:ok, [%{row_number: row_number, values: values, raw: copied} | acc]}}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end
end
