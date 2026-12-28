defmodule LocalLedger.PipelineTest do
  use ExUnit.Case, async: true

  alias LocalLedger.{
    Columns,
    CsvParser,
    JevClient,
    LedgerFormatter,
    Processor,
    Statement,
    Transaction
  }

  defp transaction(csv) do
    with {:ok, %{rows: [row]}} <- CsvParser.parse(csv), do: Transaction.from_row(row)
  end

  defp typed(fields), do: transaction("Date,Description,Type,Amount\n" <> fields <> "\n")

  test "normalizes dates and amounts" do
    assert {:ok, %{post_date: "2025-01-02", amount: "-1234.50"}} =
             typed(~s|1/2/2025,X,Sale,"($1,234.50)"|)

    assert {:ok, %{post_date: "2025-01-02"}} = typed("01/02/25,X,Sale,-5")
    assert {:ok, %{post_date: "2025-01-02"}} = typed("2025/01/02,X,Sale,-5")
  end

  test "rejects dates and amounts ledger cannot parse" do
    assert {:error, "CSV row 2 has an unrecognized date."} = typed("13/45/2025,X,Sale,-5")
    assert {:error, "CSV row 2 has an invalid amount."} = typed("01/02/2025,X,Sale,abc")
  end

  test "reads a posting date as the transaction date when it is the only date" do
    assert {:ok, %{post_date: "2025-01-02", transaction_date: "2025-01-02"}} =
             transaction("Posting Date,Description,Amount\n01/02/2025,X,-5\n")
  end

  test "ignores a zero in the unused debit column" do
    assert {:ok, %{amount: "50.00"}} =
             transaction("Date,Description,Debit,Credit\n01/02/2025,X,0.00,50.00\n")

    assert {:ok, %{amount: "-50.00"}} =
             transaction("Date,Description,Debit,Credit\n01/02/2025,X,50.00,0.00\n")
  end

  test "accepts a trailing comma but not real extra fields" do
    assert {:ok, %{amount: "-5"}} = typed("01/02/2025,X,Sale,-5,")
    assert {:error, "CSV row 2 has 5 fields; expected 4."} = typed("01/02/2025,X,Sale,-5,oops")
  end

  test "treats a negative adjustment as a charge" do
    {:ok, charge} = typed("01/02/2025,X,Adjustment,-5")
    {:ok, credit} = typed("01/02/2025,X,Adjustment,5")
    assert Transaction.kind(charge) == :expense
    assert Transaction.kind(credit) == :refund
  end

  test "keeps multi-line descriptions from injecting journal lines" do
    {:ok, tx} = typed(~s|01/02/2025,"X\ninclude /etc/passwd",Sale,-5|)
    item = %{tx: tx, account: "Expenses:X", checked: false}
    journal = LedgerFormatter.format([item], %Statement{account: "Liabilities:Card"})
    assert length(String.split(journal, "\n")) == 3
  end

  test "cleans account names and rejects unsafe ones" do
    assert LedgerFormatter.clean_account("  Expenses:Food\t Out ") == {:ok, "Expenses:Food Out"}

    assert LedgerFormatter.clean_account("X\ninclude /etc/passwd") ==
             {:ok, "X include /etc/passwd"}

    assert LedgerFormatter.clean_account("Expenses:X ; note") == :error
    assert LedgerFormatter.clean_account("(Expenses:X)") == :error
    assert LedgerFormatter.clean_account("") == :error
    assert LedgerFormatter.clean_account(42) == :error
  end

  test "unescapes HTML so a semicolon cannot cut the description short" do
    assert {:ok, %{description: "BARNES & NOBLE"}} =
             typed("01/02/2025,BARNES &amp; NOBLE,Sale,-5")
  end

  test "shows the model neither amounts nor store numbers" do
    tidy = &JevClient.tidy(%{description: &1, category: nil, amount: "-5"})

    assert tidy.("PUBLIX  #9001 TAMPA") == %{
             "description" => "PUBLIX TAMPA",
             "bank_category" => ""
           }

    assert tidy.("7-11")["description"] == "7-11"
  end

  test "names merchants without store and order numbers" do
    for {description, merchant} <- [
          {"STARBUCKS STORE 12345", "STARBUCKS STORE"},
          {"Publix  #9001", "PUBLIX"},
          {"9001 AMC EXAMPLE 12", "AMC EXAMPLE"},
          {"Prime Video*0000X0X00", "PRIME VIDEO"},
          {"SQ *ROUND RING DONUTS", "SQ *ROUND RING DONUTS"},
          {"MARATHON PETRO900001", "MARATHON"},
          {"7-ELEVEN 90001", "7-ELEVEN"},
          {"CHECK 101", "CHECK 101"},
          {"12345", "12345"}
        ] do
      assert Statement.merchant_key(description) == merchant
    end
  end

  # Every row here is remembered, a payment or recognized, so laya is never called.
  defp classify(csv, memory, filename \\ "Chase1234.csv", opts \\ []) do
    {:ok, result} = Processor.classify(csv, filename, [memory: memory] ++ opts)
    result
  end

  describe "card statements" do
    @card "Date,Description,Type,Amount\n01/02/2025,Shop 111,Sale,-5\n" <>
            "01/03/2025,SHOP #222,Sale,-6\n01/04/2025,PAY,Payment,11\n"

    test "group a merchant's branches and list payments apart" do
      review = Processor.review(classify(@card, %{"shop " => "Expenses:Snacks"}))
      assert [%{merchant: "SHOP", account: "Expenses:Snacks", source: :saved} = row] = review.rows
      assert Enum.map(row.transactions, & &1.amount) == ["-5", "-6"]
      assert [%{amount: "11"}] = review.payments
      assert %{type: :card, account: "Liabilities:Credit Card 1234"} = review.statement
    end

    test "use the merchant's own entry over an old full description" do
      memory = %{"SHOP 111" => "Expenses:Old", "SHOP" => "Expenses:New"}
      assert [%{account: "Expenses:New"}] = Processor.review(classify(@card, memory)).rows
    end

    test "apply choices, mark confirmed ones and leave rows out" do
      result = classify(@card, %{"SHOP" => "Expenses:Snacks"})

      {:ok, journal} =
        Processor.journal(result, %{
          "accounts" => %{"0" => "Expenses:Gifts"},
          "checked" => [0],
          "skip" => [2],
          "statement_account" => "Liabilities:Visa",
          "payment_account" => "Assets:Checking:Schwab"
        })

      assert journal == """
             2025-01-03\t2025-01-03; SHOP #222; Sale\t;
             \t; Checked: yes
             \tExpenses:Gifts
             \tLiabilities:Visa\t\t\t$-6

             2025-01-04\t2025-01-04; PAY; Payment\t;
             \tAssets:Checking:Schwab
             \tLiabilities:Visa\t\t\t$11\
             """
    end

    test "reject unusable accounts and keep journal lines from being injected" do
      result = classify(@card, %{"SHOP" => "Expenses:X\ninclude /etc/passwd"})
      bad = %{"accounts" => %{"0" => "; note"}, "statement_account" => "(X)"}
      assert {:error, {:invalid, ["0", "statement_account"]}} = Processor.journal(result, bad)
      assert {:error, "Every" <> _} = Processor.journal(result, %{"skip" => [2, 3, 4]})
      assert {:ok, journal} = Processor.journal(result, %{"accounts" => "nonsense", "skip" => 1})
      refute journal =~ "\ninclude"
    end

    test "ignore malformed memory" do
      csv = "Date,Description,Type,Amount\n01/02/2025,PAY,Payment,5\n"
      for memory <- [nil, ["PAY"], %{"PAY" => 42}], do: assert(classify(csv, memory).groups == [])
    end
  end

  describe "checking statements" do
    @schwab """
    Transactions  for Checking account XXXXXX-561234 as of 01/16/2021 20:44:11 ET
    "Date","Type","Check #","Description","Withdrawal (-)","Deposit (+)","RunningBalance"
    "Pending Transactions are not reflected within this sort criterion."
    "Posted Transactions"
    "12/31/2020","INTADJUST","","Interest Paid","","$1.16","$46,377.90"
    "12/30/2020","ACH","","ACME PAYROLL 201229","","$4,401.82","$46,376.74"
    "12/29/2020","ACH","","CHASE CREDIT CRD AUTOPAY 201228","$745.24","","$41,974.92"
    "12/28/2020","CHECK","101","Check Paid #101","$50.00","","$42,720.16"
    """

    test "are read as downloaded and post against the bank account" do
      result = classify(@schwab, nil, "XXXXXX561234_Checking.CSV")
      assert %{type: :checking, id: "1234"} = result.statement

      assert [
               {"INTEREST PAID (deposit)", "Income:Interest"},
               {"ACME PAYROLL (deposit)", "Income:Salary"},
               {"CHASE CREDIT CRD AUTOPAY", "Liabilities:Credit Card"},
               {"CHECK PAID #101", "Expenses:Miscellaneous"}
             ] = Enum.map(result.groups, &{&1.merchant, &1.account})

      {:ok, journal} = Processor.journal(result, %{})
      assert journal =~ "\tIncome:Interest\n\tAssets:Checking:Bank Account\t\t\t$1.16"
      assert journal =~ "\tLiabilities:Credit Card\n\tAssets:Checking:Bank Account\t\t\t$-745.24"
    end

    test "keep deposits apart from spending at the same merchant" do
      csv =
        "Date,Description,Withdrawal,Deposit\n01/02/2025,VENMO 1111,5,\n01/03/2025,VENMO 2222,,7\n"

      memory = %{"VENMO" => "Expenses:Fun", "VENMO (deposit)" => "Income:Friends"}

      assert ["Expenses:Fun", "Income:Friends"] =
               Enum.map(classify(csv, memory).groups, & &1.account)
    end

    test "can be chosen by hand" do
      csv = "Date,Description,Amount\n01/02/2025,ACME PAYROLL,100\n"
      assert classify(csv, nil, "x.csv", statement: "checking").statement.type == :checking
    end
  end

  describe "files from other banks" do
    @blockfi """
    Settled Transactions,,,,
    Tran ID,Transaction Date/Time,Kind,Transaction Amount,Merchant
    9,3/30/2022 6:00,DOMESTIC SALE,"$1,029.95 ",PUBLIX #9002
    8,3/29/2022 6:00,DOMESTIC SALE,$5.00 ,CAFE
    7,3/29/2022 6:00,DOMESTIC SALE,$5.00 ,CAFE
    6,3/28/2022 5:00,PRE AUTHORIZATION,$5.00 ,CAFE
    5,3/27/2022 5:00,AUTO ACH PAYMENT,-$40.00 ,PAYMENT
    Unbilled Transactions,,,,
    Tran ID,Transaction Date/Time,Kind,Transaction Amount,Merchant
    9,3/30/2022 6:00,DOMESTIC SALE,"$1,029.95 ",PUBLIX #9002
    4,3/26/2022 5:00,MERCHANDISE RETURN,-$3.00 ,CAFE
    """

    test "ask about new columns, then use the answer" do
      assert {:columns, preview, _} = Processor.classify(@blockfi, "blockfi.csv")

      assert %{"date" => 1, "description" => 4, "amount" => 3, "type" => 2} = preview.mapping
      assert preview.mapping["positive"] == "spending"

      assert preview.mapping["kinds"] == %{
               "PRE AUTHORIZATION" => "skip",
               "AUTO ACH PAYMENT" => "payment"
             }

      # As the browser sends it back
      mapping = preview.mapping |> JSON.encode!() |> JSON.decode!()
      memory = %{"PUBLIX" => "Expenses:Food", "CAFE" => "Expenses:Food"}

      assert {:ok, result} =
               Processor.classify(@blockfi, "blockfi.csv",
                 memory: memory,
                 columns: %{preview.signature => mapping}
               )

      amounts = for group <- result.groups, tx <- group.txs, do: tx.amount
      # Both identical coffees stay; the purchase listed again under "Unbilled" does not.
      assert Enum.sort(amounts) == ["-1029.95", "-5.00", "-5.00", "3.00"]
      assert [%{amount: "40.00", post_date: "2022-03-27"}] = result.payments
    end

    test "are asked about when purchases look positive" do
      csv = "Date,Description,Amount\n01/02/2025,CAFE,5.00\n01/03/2025,SHOP,9.00\n"

      assert {:columns, %{mapping: %{"positive" => "spending"}}, reason} =
               Processor.classify(csv, "bank.csv")

      assert reason =~ "positive"
    end

    test "can have no column names, split amounts and day-first dates" do
      assert {:columns, %{labels: ["Column 1" | _], mapping: %{"date" => 0, "amount" => 1}}, _} =
               Processor.classify(~s("01/02/2025","-5.00","*","","CAFE"\n), "bank.csv")

      csv = "When,What,Paid out,Paid in\n31/01/2025,CAFE,5.00,\n02/02/2025,JOB,,9.00\n"

      assert {:columns, %{signature: signature, mapping: mapping}, _} =
               Processor.classify(csv, "bank.csv")

      assert %{"amount" => 2, "money_in" => 3, "day_first" => true} = mapping

      {:ok, file} = CsvParser.parse(csv)

      assert [{:ok, %{post_date: "2025-01-31", amount: "-5.00"}}, {:ok, second}] =
               file.rows |> Columns.apply_mapping(mapping) |> Enum.map(&Transaction.from_row/1)

      assert %{post_date: "2025-02-02", amount: "9.00"} = second
      assert signature == "When|What|Paid out|Paid in"
    end

    test "ignore malformed answers" do
      for bad <- ["x", %{"date" => 99, "description" => 0, "amount" => 1}, %{}] do
        columns = %{"Tran ID|Transaction Date/Time|Kind|Transaction Amount|Merchant" => bad}
        assert {:columns, _, _} = Processor.classify(@blockfi, "blockfi.csv", columns: columns)
      end

      assert {:error, "This does not look like" <> _} =
               Processor.classify("a;b\n1;2\n", "bank.csv")
    end
  end
end
