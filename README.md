# Local Ledger

[Local Ledger](https://local-ledger.com): an application that classifies credit card CSV transactions with a small AI model you train yourself and outputs data in the Plain Text Accounting ([ledger](https://plaintextaccounting.org/)) format.

- classification runs on the same server as the app, with no external API calls

## Dependencies

- Elixir (via [asdf](https://asdf-vm.com/))
- [ledger-cli](https://ledger-cli.org/) (`brew install ledger` on macOS, `apt install ledger` on Debian/Ubuntu)
- Python 3.10+ for the classifier

## To Run Locally

```bash
mix deps.get
mix run --no-halt
```

Visit `http://localhost:4000`. Without the classifier running, transactions from merchants you have not already categorized fall back to `Expenses:Miscellaneous`.

To get suggestions, run `bash scripts/setup_classifier_macos.sh`, train a model (see below), then start it:

```bash
~/.local-ledger/venv/bin/python -I scripts/serve_classifier.py ~/.local-ledger/model
```

## Hetzner Deployment

The classifier runs on the server as a systemd service. It listens on Docker's bridge address (`172.17.0.1`), which the app's container can reach as `host.docker.internal` and the internet cannot reach at all. It needs under 1 GB of memory.

1. **Send the model.** From the machine where you trained it:

   ```bash
   bash scripts/deploy_classifier.sh --setup
   ```

   This installs the classifier, uploads `~/.local-ledger/model` and prints how long one merchant takes. After retraining, run it without `--setup`. The model learned from your own transactions, so it is not in this repository.

2. **Add a GitHub secret** under Settings → Secrets → Actions: `HETZNER_SSH_PRIVATE_KEY`. No Docker registry is needed: Kamal runs a temporary one during the deploy.

3. **Push to `main`** or start the workflow by hand. GitHub Actions runs `kamal deploy`. It stops first if the classifier is not running.

If you change `priv/classifier/accounts.json`, retrain and send the model before deploying the app.

To look at it on the server: `systemctl status classifier`, `journalctl -u classifier -f`, `curl 172.17.0.1:8001/health`.

## Classification Pipeline

1. **Guess** — each merchant gets an account from the categories saved in your browser or, for new ones, from the classifier (`POST /classify`). Store and order numbers are ignored, so one choice covers every branch
2. **Review** — each merchant appears as soon as it is guessed, so you can start checking right away. Once all are in, the least certain come first, unless you have already started; then a button sorts them. You fix what is wrong and tick what looks right
3. **Journal** — the server formats the entries, marks the ticked ones `; Checked: yes`, and runs `ledger` for the balances

Chase card and checking files and Schwab checking files work as downloaded. For other layouts the page asks which column is which, what a positive amount means and which kinds of row to leave out (`LocalLedger.Columns`), then remembers the answer in the browser. On checking statements, interest, payroll, transfers, card payments and ATM withdrawals are recognized by their wording; the classifier only sees the remaining spending.

If the classifier is unreachable, new merchants are set to `Expenses:Miscellaneous` and the page says so.

Your categories, imported account names, bank layouts and fingerprints of earlier transactions (to spot overlapping statements) are kept in your browser's `localStorage`. Categories and layouts are sent with each upload and used for that upload only. The server stores nothing.

## Fine-tuning

```bash
python3 -I scripts/build_eval_set.py ~/ledger priv/data/eval                          # labels from your own ledger files
~/.local-ledger/venv/bin/python -I scripts/train_classifier.py priv/data/eval --out ~/.local-ledger/model  # under a minute on an M1 Pro
```

To retrain on the 1st of each month, run `bash scripts/install_retrain_job.sh`. Save downloaded journals anywhere under `~/ledger`. The job waits for 50 new merchants you ticked, trains, and switches models only if the new one does better on held-out merchants. The old one stays in `~/.local-ledger/model-previous`.

The model is [bge-base-en-v1.5](https://huggingface.co/BAAI/bge-base-en-v1.5), a general text encoder, with one output per account in `priv/classifier/accounts.json`. It knows only the accounts it was trained on, so retrain after changing the list. `priv/classifier/examples.json` holds well-known merchants for accounts your own history may barely cover: some to train on, others only to check with. Every training row is repeated without its bank category, because many banks give none. The model learns from real transactions: keep it and `priv/data/` private.

## License

[MIT](LICENSE)
