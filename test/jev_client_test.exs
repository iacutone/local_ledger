defmodule LocalLedger.JevClientTest do
  use ExUnit.Case

  alias LocalLedger.{BatchSocket, JevClient}

  defmodule FakeLaya do
    import Plug.Conn

    def init(options), do: options

    def call(conn, test: test, choice: choice) do
      {:ok, body, conn} = read_body(conn)
      send(test, {:asked, JSON.decode!(body)})

      answer = %{answers: %{account: %{choice: choice, answer_confidence: 0.9}}}
      conn |> put_resp_content_type("application/json") |> send_resp(200, JSON.encode!(answer))
    end
  end

  setup_all do
    # The suite runs without starting the app.
    {:ok, _} = Application.ensure_all_started([:plug_cowboy, :finch])

    unless Process.whereis(LocalLedger.Finch),
      do: start_supervised!({Finch, name: LocalLedger.Finch})

    :ok
  end

  defp start_laya(choice) do
    options = [port: 0, ref: __MODULE__, ip: {127, 0, 0, 1}]

    start_supervised!(
      {Plug.Cowboy,
       scheme: :http, plug: {FakeLaya, test: self(), choice: choice}, options: options}
    )

    use_laya("http://127.0.0.1:#{:ranch.get_port(__MODULE__)}")
  end

  defp use_laya(url) do
    before = Application.get_env(:local_ledger, :laya_base_url)
    Application.put_env(:local_ledger, :laya_base_url, url)
    on_exit(fn -> Application.put_env(:local_ledger, :laya_base_url, before) end)
  end

  defp classify(choice) do
    start_laya(choice)
    JevClient.classify(%{description: "BLUE HARBOR COFFEE", category: ""})
  end

  test "asks with short account names and answers with full ones" do
    assert {:ok, %{account: "Expenses:Food:Coffee", confidence: 0.9}} = classify("Food:Coffee")
    assert_received {:asked, %{"questions" => %{"account" => %{"criteria" => options}}}}
    assert "Food:Coffee" in options
    refute Enum.any?(options, &String.starts_with?(&1, "Expenses:"))
    assert Enum.all?(options, &(("Expenses:" <> &1) in JevClient.account_names()))
  end

  test "refuses an account that was not offered" do
    assert {:error, :bad_response} = classify("Expenses:Food:Coffee")
  end

  describe "a review sent in parts" do
    @csv "Date,Description,Type,Amount\n01/02/2025,NEW ONE,Sale,-5\n" <>
           "01/03/2025,KNOWN,Sale,-6\n01/04/2025,NEW TWO,Sale,-7\n01/05/2025,PAY,Payment,9\n"

    defp process(memory) do
      {:ok, state} = BatchSocket.websocket_init([])
      payload = %{action: "process", csv_content: @csv, filename: "Chase1234.csv", memory: memory}
      {:ok, state} = BatchSocket.websocket_handle({:text, JSON.encode!(payload)}, state)
      messages(state, [])
    end

    # What the browser is sent, up to the end of the review, and the final state.
    defp messages(state, sent) do
      receive do
        {kind, _} = info when kind in [:send, :classified] ->
          {:reply, {:text, json}, state} = BatchSocket.websocket_info(info, state)
          sent = [JSON.decode!(json) | sent]
          if kind == :classified, do: {Enum.reverse(sent), state}, else: messages(state, sent)
      after
        5_000 -> flunk("The review never finished.")
      end
    end

    test "lists every merchant first, then each guess in the file's order" do
      start_laya("Food:Coffee")
      {[review | rest], state} = process(%{"KNOWN" => "Expenses:Gifts"})

      assert %{"type" => "review", "rows" => rows, "payments" => [%{"amount" => "9"}]} = review

      assert [{"NEW ONE", "pending", nil}, {"NEW TWO", "pending", nil}, {"KNOWN", "saved", _}] =
               Enum.map(rows, &{&1["merchant"], &1["source"], &1["account"]})

      coffee = %{"account" => "Expenses:Food:Coffee", "confidence" => 0.9, "source" => "guess"}

      assert rest == [
               Map.merge(coffee, %{"type" => "guess", "id" => 0}),
               Map.merge(coffee, %{"type" => "guess", "id" => 2}),
               %{"type" => "review_done"}
             ]

      assert Enum.map(state.result.groups, & &1.source) == [:guess, :saved, :guess]
    end

    test "asks the model nothing when every merchant is known" do
      start_laya("Food:Coffee")
      memory = Map.new(["NEW ONE", "NEW TWO", "KNOWN"], &{&1, "Expenses:Gifts"})
      assert {[%{"type" => "review"}, %{"type" => "review_done"}], _} = process(memory)
      refute_received {:asked, _}
    end

    test "still finishes when laya cannot be reached" do
      use_laya("http://127.0.0.1:1")
      {[_review | rest], _} = process(%{})

      assert ["failed", "failed", "failed", nil] = Enum.map(rest, & &1["source"])
      assert %{"account" => "Expenses:Miscellaneous"} = hd(rest)
    end
  end
end
