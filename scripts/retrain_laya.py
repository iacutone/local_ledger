#!/usr/bin/env python3
"""Retrain laya from your own ledger files, and keep the result only if it is better.

    ~/.laya/venv/bin/python -I scripts/retrain_laya.py            # what the monthly job runs
    ~/.laya/venv/bin/python -I scripts/retrain_laya.py --min-new 0  # train now regardless

Learns only from entries labeled by hand or marked "Checked: yes" in the journal,
so it never trains on its own unreviewed guesses. Everything stays on this machine.
Install the monthly job with scripts/install_retrain_job.sh.
"""
import argparse
import json
import pathlib
import shutil
import subprocess
import sys
import time

SCRIPTS = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPTS))


def say(message):
    print(time.strftime("%Y-%m-%d %H:%M"), message, flush=True)


def notify(message):
    say(message)
    if sys.platform == "darwin":
        subprocess.run(["osascript", "-e", "on run argv", "-e",
                        'display notification (item 1 of argv) with title "Local Ledger"', "-e", "end run", message],
                       check=False, capture_output=True)


def labeled_merchants(data):
    return {json.loads(line)["merchant"] for name in ("train", "dev", "test")
            for line in (data / f"{name}.jsonl").read_text().splitlines()}


def test_score(folder, rows):
    from train_laya import items, load_model, predict, score
    model, tok, _, device = load_model(str(folder))
    return score(rows, predict(model, tok, items(tok, rows), device))


def run(a):
    models, data = a.models.expanduser(), a.data
    current, candidate, previous = models / "tuned", models / "candidate", models / "tuned-previous"

    subprocess.run([sys.executable, "-I", SCRIPTS / "build_eval_set.py", a.ledger, data], check=True)
    known = current / "merchants.json"
    new = labeled_merchants(data) - set(json.loads(known.read_text()) if known.exists() else [])
    if len(new) < a.min_new:
        say(f"{len(new)} new merchants, waiting for {a.min_new}. Nothing to do.")
        return

    say(f"{len(new)} new merchants. Training...")
    shutil.rmtree(candidate, ignore_errors=True)
    subprocess.run([sys.executable, "-I", SCRIPTS / "train_laya.py", data, "--epochs", "3", "--out", candidate],
                   check=True)

    from train_laya import blank, load, score, usual
    rows = load(data / "test.jsonl")
    rows += blank(rows)  # many banks give no category, so both cases count
    after = test_score(candidate, rows)
    before = test_score(current, rows) if current.exists() else score(rows, usual(rows))
    say(f"held-out merchants: current {before:.1%}, new {after:.1%}")
    if after <= before:
        shutil.rmtree(candidate)
        notify(f"The retrained model was no better ({after:.0%} against {before:.0%}), so nothing changed.")
        return

    shutil.rmtree(previous, ignore_errors=True)
    if current.exists():
        current.rename(previous)
    candidate.rename(current)
    notify(f"New model installed: {after:.0%} right, up from {before:.0%}. Restart laya-serve to use it.")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--ledger", type=pathlib.Path, default=pathlib.Path("~/ledger"))
    p.add_argument("--models", type=pathlib.Path, default=pathlib.Path("~/.laya"))
    p.add_argument("--data", type=pathlib.Path, default=SCRIPTS.parent / "priv/data/eval")
    p.add_argument("--min-new", type=int, default=50)
    try:
        run(p.parse_args())
    except Exception as error:
        notify(f"Retraining failed: {error}"[:200])
        raise


if __name__ == "__main__":
    main()
