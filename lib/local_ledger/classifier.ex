defmodule LocalLedger.Classifier do
  @moduledoc """
  HTTP client for `scripts/serve_classifier.py`, the model that suggests an account.

  The accounts live in `priv/classifier/accounts.json`, which training also reads.
  The model knows only the accounts it was trained on, so retrain after changing them.
  """

  require Logger

  @accounts_path Path.expand("../../priv/classifier/accounts.json", __DIR__)
  @external_resource @accounts_path
  @accounts @accounts_path |> File.read!() |> JSON.decode!()

  @doc "Accounts to offer in the UI. The model picks only from its own list."
  @spec account_names() :: [String.t()]
  def account_names, do: Enum.sort(["Assets:Cash" | @accounts])

  @doc """
  Returns the model's best account and its probability.

  Sends the description and bank category, never the amount or date.
  `{:error, :unreachable}` means the classifier did not answer at all.
  """
  @spec classify(map()) ::
          {:ok, %{account: String.t(), confidence: float()}}
          | {:error, :unreachable | :bad_response}
  def classify(transaction) do
    body =
      JSON.encode!(%{
        "description" => to_string(transaction.description),
        "bank_category" => to_string(transaction.category)
      })

    base_url = Application.get_env(:local_ledger, :classifier_url, "http://localhost:8001")
    headers = [{"content-type", "application/json"}]

    # Never log the transaction: it is the user's financial data.
    case Finch.build(:post, "#{base_url}/classify", headers, body)
         |> Finch.request(LocalLedger.Finch, receive_timeout: 30_000) do
      {:ok, %Finch.Response{status: 200, body: body}} ->
        parse_response(body)

      {:ok, %Finch.Response{status: status}} ->
        Logger.warning("The classifier returned HTTP #{status}")
        {:error, :bad_response}

      {:error, reason} ->
        Logger.warning("The classifier request failed: #{inspect(reason)}")
        {:error, :unreachable}
    end
  end

  defp parse_response(body) do
    case JSON.decode(body) do
      {:ok, %{"account" => account, "confidence" => confidence}}
      when account in @accounts and is_number(confidence) ->
        {:ok, %{account: account, confidence: confidence * 1.0}}

      _ ->
        Logger.warning("Unexpected answer from the classifier. Was it trained on other accounts?")
        {:error, :bad_response}
    end
  end
end
