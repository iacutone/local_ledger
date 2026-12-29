defmodule LocalLedger.JevClient do
  @moduledoc """
  HTTP client for laya-serve's Jev-compatible classification endpoint.

  Asks which account one transaction belongs to. The question lives in
  `priv/laya/question.json`, which `scripts/train_laya.py` also trains on: a
  fine-tuned model must be asked exactly what it was trained to answer.
  """

  require Logger

  @question_path Path.expand("../../priv/laya/question.json", __DIR__)
  @external_resource @question_path
  @question @question_path |> File.read!() |> JSON.decode!()

  # laya rereads every option for every merchant, so the shared prefix is left out
  # of the question and added back to the answer. Keep in step with eval_laya.py.
  @prefix "Expenses:"
  @options Enum.map(@question["accounts"], &String.replace_prefix(&1, @prefix, ""))

  # laya splits its token budget across all options and silently cuts each one
  # short, so the budget must fit every account. Keep in step with eval_laya.py.
  @max_len 1024
  @head_max_len 896

  @doc "Accounts to offer in the UI. The model picks only from the question's list."
  @spec account_names() :: [String.t()]
  def account_names, do: Enum.sort(["Assets:Cash" | @question["accounts"]])

  @doc """
  Returns the model's best account and its probability.

  `{:error, :unreachable}` means laya-serve did not answer at all.
  """
  @spec classify(map()) ::
          {:ok, %{account: String.t(), confidence: float()}}
          | {:error, :unreachable | :bad_response}
  def classify(transaction) do
    body =
      JSON.encode!(%{
        "model" => Application.get_env(:local_ledger, :laya_model, "ledger"),
        "max_len" => @max_len,
        "head_max_len" => @head_max_len,
        "state" => tidy(transaction),
        "questions" => %{
          "account" => %{
            "type" => "choice",
            "instructions" => @question["instructions"],
            "criteria" => @options
          }
        }
      })

    base_url = Application.get_env(:local_ledger, :laya_base_url, "http://localhost:8000")
    headers = [{"content-type", "application/json"}]

    # Never log the transaction: it is the user's financial data.
    case Finch.build(:post, "#{base_url}/v1/systemone", headers, body)
         |> Finch.request(LocalLedger.Finch, receive_timeout: 30_000) do
      {:ok, %Finch.Response{status: 200, body: body}} ->
        parse_response(body)

      {:ok, %Finch.Response{status: status}} ->
        Logger.warning("laya-serve returned HTTP #{status}; is LAYA_MODEL one it serves?")
        {:error, :bad_response}

      {:error, reason} ->
        Logger.warning("laya-serve request failed: #{inspect(reason)}")
        {:error, :unreachable}
    end
  end

  @doc """
  What the model sees: no amount, and no store or order numbers.
  Keep in step with `tidy` in scripts/eval_laya.py.
  """
  @spec tidy(map()) :: %{String.t() => String.t()}
  def tidy(transaction) do
    description = to_string(transaction.description)

    text =
      description
      |> String.replace(~r/\S*\d\S*/u, " ")
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()

    %{
      "description" => if(text == "", do: description, else: text),
      "bank_category" => to_string(transaction.category)
    }
  end

  defp parse_response(body) do
    with {:ok, %{"answers" => %{"account" => answer}}} <- JSON.decode(body),
         %{"choice" => account, "answer_confidence" => confidence}
         when account in @options and is_number(confidence) <- answer do
      {:ok, %{account: @prefix <> account, confidence: confidence * 1.0}}
    else
      _ ->
        Logger.warning("Unexpected response shape from laya-serve")
        {:error, :bad_response}
    end
  end
end
