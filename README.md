# Local Ledger

[Local Ledger](https://local-ledger.com): an application that classifies credit card CSV transactions using [Laya](https://huggingface.co/convaiinnovations/laya) and outputs data in the Plain Text Accounting ([ledger](https://plaintextaccounting.org/)) format.

- classification runs on the same server as the app, with no external API calls

## Dependencies

- Elixir (via [asdf](https://asdf-vm.com/))
- [ledger-cli](https://ledger-cli.org/) (`brew install ledger` on macOS, `apt install ledger` on Debian/Ubuntu)
- Python 3.10+ with [laya-serve](https://huggingface.co/convaiinnovations/laya)

## To Run Locally

```bash
mix deps.get
mix run --no-halt
```

Visit `http://localhost:4000`. Without laya-serve running, transactions from merchants you have not already categorized fall back to `Expenses:Miscellaneous`.

To classify with Laya, install it with `bash scripts/setup_laya_macos.sh`, train the model (see below), then run `~/.laya/start.sh`. Without a trained model, start `~/.laya/venv/bin/laya-serve` and run the app with `LAYA_MODEL=typed-decisions`; expect far worse guesses.

## Hetzner Deployment

laya-serve runs on the server as a systemd service. It listens on Docker's bridge address (`172.17.0.1`), which the app's container can reach as `host.docker.internal` and the internet cannot reach at all. It needs about 2 GB of memory.

1. **Send the model.** From the machine where you trained it:

   ```bash
   bash scripts/deploy_laya.sh --setup
   ```

   This installs laya-serve, adds 2 GB of swap if the server has none, uploads `~/.laya/tuned` and prints how long one merchant takes. After retraining, run it without `--setup`. The model learned from your own transactions, so it is not in this repository.

2. **Add GitHub secrets** under Settings → Secrets → Actions: `REGISTRY_USERNAME`, `REGISTRY_PASSWORD` and `HETZNER_SSH_PRIVATE_KEY`.

3. **Push to `main`** or start the workflow by hand. GitHub Actions runs `kamal deploy`. It stops first if laya is not serving the model.

If you change `priv/laya/question.json`, retrain and send the model before deploying the app.

To look at it on the server: `systemctl status laya`, `journalctl -u laya -f`, `curl 172.17.0.1:8000/health`.

## Classification Pipeline

1. **Guess** — each merchant gets an account from the categories saved in your browser or, for new ones, from Laya (`POST /v1/systemone`). Store and order numbers are ignored, so one choice covers every branch
2. **Review** — each merchant appears as soon as it is guessed, so you can start checking right away. Once all are in, the least certain come first, unless you have already started; then a button sorts them. You fix what is wrong and tick what looks right
3. **Journal** — the server formats the entries, marks the ticked ones `; Checked: yes`, and runs `ledger` for the balances

Chase card and checking files and Schwab checking files work as downloaded. For other layouts the page asks which column is which, what a positive amount means and which kinds of row to leave out (`LocalLedger.Columns`), then remembers the answer in the browser. On checking statements, interest, payroll, transfers, card payments and ATM withdrawals are recognized by their wording; Laya only sees the remaining spending.

If laya-serve is unreachable, new merchants are set to `Expenses:Miscellaneous` and the page says so.

Your categories, imported account names, bank layouts and fingerprints of earlier transactions (to spot overlapping statements) are kept in your browser's `localStorage`. Categories and layouts are sent with each upload and used for that upload only. The server stores nothing.

## Fine-tuning

```bash
python3 -I scripts/build_eval_set.py ~/ledger priv/data/eval                          # labels from your own ledger files
~/.laya/venv/bin/python -I scripts/train_laya.py priv/data/eval --out ~/.laya/tuned   # about 3 minutes per epoch on an M1 Pro
```

To retrain on the 1st of each month, run `bash scripts/install_retrain_job.sh`. Save downloaded journals anywhere under `~/ledger`. The job waits for 50 new merchants you ticked, trains, and switches models only if the new one does better on held-out merchants. The old one stays in `~/.laya/tuned-previous`.

`priv/laya/question.json` holds the accounts and the question. Laya rereads the whole list for every merchant, so it has names only, sent without `Expenses:`; adding descriptions made it three times slower. The app, training and evaluation all read it, so retrain after changing it. `priv/laya/examples.json` holds well-known merchants for accounts your own history may barely cover: some to train on, others only to check with. Half of the training rows are repeated without a bank category, because many banks give none. The model learns from real transactions: keep it and `priv/data/` private.

## License

[MIT](LICENSE)
