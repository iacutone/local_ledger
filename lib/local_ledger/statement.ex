defmodule LocalLedger.Statement do
  @moduledoc """
  What kind of account an export is for. That decides which rows need a category
  and which account they post against.
  """

  alias LocalLedger.Transaction

  defstruct type: :card, id: "", account: nil, payment_account: "Assets:Checking:Bank Account"

  @type t :: %__MODULE__{
          type: :card | :checking,
          id: String.t(),
          account: String.t(),
          payment_account: String.t()
        }

  @doc "Detects the statement from its columns and filename; `type` overrides the guess."
  @spec detect([String.t()], String.t() | nil, String.t() | nil) :: t()
  def detect(headers, filename, type \\ nil) do
    type =
      case type do
        "card" -> :card
        "checking" -> :checking
        _ -> if checking?(headers, filename), do: :checking, else: :card
      end

    id = last_four(filename) || ""

    account =
      case type do
        :card -> String.trim("Liabilities:Credit Card #{id}")
        :checking -> "Assets:Checking:Bank Account"
      end

    %__MODULE__{type: type, id: id, account: account}
  end

  @doc "Last four digits in names like Chase1234_Activity.csv or XXXXXX561234_Checking.csv."
  @spec last_four(String.t() | nil) :: String.t() | nil
  def last_four(filename) do
    case Regex.run(~r/\A(?:[A-Za-z]+|X+\d*)(\d{4})(?!\d)/, Path.basename(filename || "")) do
      [_, four] -> four
      _ -> nil
    end
  end

  @doc """
  How to treat a row: `:payment` moves money between the card and `payment_account`,
  `{:guess, account}` is a likely account the model was not trained on, and
  `:classify` is for the model.
  """
  @spec route(t(), Transaction.t()) :: :payment | {:guess, String.t()} | :classify
  def route(%{type: :card}, tx) do
    if Transaction.kind(tx) == :payment, do: :payment, else: :classify
  end

  # These are transaction kinds that bank exports share, not merchants.
  def route(%{type: :checking}, tx) do
    text = String.upcase("#{tx.type} #{tx.description}")
    deposit? = Transaction.positive?(tx.amount)

    cond do
      text =~ ~r/\bINTEREST\b|INTADJUST/ and deposit? -> {:guess, "Income:Interest"}
      text =~ ~r/PAYROLL|DIR(ECT)? DEP|SALARY/ and deposit? -> {:guess, "Income:Salary"}
      text =~ ~r/CREDIT CA?RD|CARDMEMBER/ -> {:guess, "Liabilities:Credit Card"}
      text =~ ~r/\bATM\b/ -> {:guess, "Assets:Cash"}
      text =~ ~r/\bTRANSFER\b/ -> {:guess, "Assets:Transfer"}
      deposit? -> {:guess, "Income:Other"}
      text =~ ~r/\A(CHECK|CHK)\b/ -> {:guess, "Expenses:Miscellaneous"}
      true -> :classify
    end
  end

  @doc """
  Names the merchant without store, order or reference numbers, so one choice
  covers every branch. On checking statements money in is kept apart from money out.
  """
  @spec merchant(t(), Transaction.t()) :: String.t()
  def merchant(statement, tx) do
    key = merchant_key(tx.description)

    if statement.type == :checking and Transaction.positive?(tx.amount),
      do: key <> " (deposit)",
      else: key
  end

  @spec merchant_key(String.t()) :: String.t()
  def merchant_key(description) do
    full = description |> String.replace(~r/\s+/u, " ") |> String.trim() |> String.upcase()

    key =
      full
      # Order ids: "PRIME VIDEO*0000X0X00"
      |> String.replace(~r/(?<=[^\s*])\*\S*\d\S*/u, "")
      # Store numbers, dates and phone numbers. Keeps names such as 7-ELEVEN.
      |> String.replace(~r/#\s*\S*\d\S*|\S*\d{3,}\S*|(?<!\S)\d+(?!\S)/u, " ")
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()

    # Every check goes to someone else, so the number is all that tells them apart.
    if key == "" or key =~ ~r/\A(CHECK|CHK)( PAID| #)?\z/, do: full, else: key
  end

  # Card exports never have these columns.
  defp checking?(headers, filename) do
    Enum.any?(["withdrawal", "deposit", "runningbalance", "check_or_slip"], &(&1 in headers)) or
      String.downcase(filename || "") =~ "checking"
  end
end
