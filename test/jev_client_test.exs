defmodule LocalLedger.JevClientTest do
  use ExUnit.Case

  alias LocalLedger.JevClient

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

  defp classify(choice) do
    options = [port: 0, ref: __MODULE__, ip: {127, 0, 0, 1}]

    start_supervised!(
      {Plug.Cowboy,
       scheme: :http, plug: {FakeLaya, test: self(), choice: choice}, options: options}
    )

    before = Application.get_env(:local_ledger, :laya_base_url)

    Application.put_env(
      :local_ledger,
      :laya_base_url,
      "http://127.0.0.1:#{:ranch.get_port(__MODULE__)}"
    )

    on_exit(fn -> Application.put_env(:local_ledger, :laya_base_url, before) end)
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
end
