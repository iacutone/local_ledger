#!/usr/bin/env python3
"""Train the classifier on the labeled set from build_eval_set.py, on this machine.

    ~/.local-ledger/venv/bin/python -I scripts/train_classifier.py priv/data/eval --out ~/.local-ledger/model

Prints accuracy on merchants it never saw: dev.jsonl, with and without bank
categories, and the held-back merchants in priv/classifier/examples.json. Once
the settings are settled, score test.jsonl a single time:

    ~/.local-ledger/venv/bin/python -I scripts/train_classifier.py priv/data/eval --score ~/.local-ledger/model
"""
import argparse
import json
import pathlib
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import torch
import torch.nn.functional as F
from classifier import Classifier, text
from eval_classifier import blank, score, usual

SETTINGS = pathlib.Path(__file__).resolve().parent.parent / "priv/classifier"
ACCOUNTS = json.loads((SETTINGS / "accounts.json").read_text())
EPOCHS, BATCH = 8, 32
ENCODER_RATE, HEAD_RATE = 5e-5, 2e-3


def load(path):
    return [json.loads(line) for line in path.read_text().splitlines()]


def examples(split):
    """Well-known merchants, for accounts one person's history barely covers."""
    return [{"state": {"description": e["description"], "bank_category": e["bank_category"]},
             "label": e["account"], "accepted": [e["account"]], "merchant": e["description"]}
            for e in json.loads((SETTINGS / "examples.json").read_text())[split]]


def report(model, checks):
    for name, rows in checks.items():
        answers = model.predict([r["state"] for r in rows])
        sure = [a[0] in r["accepted"] for r, a in zip(rows, answers) if a[1] >= 0.8]
        print(f"  {name:12} bar {score(rows, usual(rows)):.0%}  model {score(rows, answers):.0%}"
              f"  ({sum(sure)} of the {len(sure)} it was sure about, out of {len(rows)})", flush=True)


def train(data, out):
    rows, dev = load(data / "train.jsonl") + examples("train"), load(data / "dev.jsonl")
    rows += blank(rows)  # many banks give no category, so it must learn names too
    torch.manual_seed(0)
    device = "mps" if torch.backends.mps.is_available() else "cuda" if torch.cuda.is_available() else "cpu"
    model = Classifier.untrained(ACCOUNTS, device)
    texts = [text(r["state"]) for r in rows]
    labels = torch.tensor([ACCOUNTS.index(r["label"]) for r in rows])
    print(f"{device}, {len(rows)} rows, {len(ACCOUNTS)} accounts", flush=True)

    groups = [{"params": model.encoder.parameters(), "lr": ENCODER_RATE}, {"params": [model.head, model.bias], "lr": HEAD_RATE}]
    optimizer = torch.optim.AdamW(groups, weight_decay=0.01)
    steps = EPOCHS * -(-len(rows) // BATCH)
    schedule = torch.optim.lr_scheduler.LambdaLR(optimizer, lambda step: min(1, (step + 1) / 20) * (1 - step / steps))
    started = time.time()
    model.train()
    for epoch in range(EPOCHS):
        total = 0.0
        for chosen in torch.randperm(len(rows)).split(BATCH):
            loss = F.cross_entropy(model([texts[i] for i in chosen]), labels[chosen].to(device), label_smoothing=0.05)
            optimizer.zero_grad()
            loss.backward()
            optimizer.step()
            schedule.step()
            total += loss.item() * len(chosen)
        print(f"epoch {epoch + 1}/{EPOCHS}  loss {total / len(rows):.2f}  {time.time() - started:.0f}s", flush=True)

    model.eval()
    report(model, {"dev": dev, "no category": blank(dev), "examples": examples("check")})
    out = out.expanduser()
    model.save(out)
    # retrain_classifier.py compares this with later data to count new merchants.
    known = {r["merchant"] for name in ("train", "dev", "test") for r in load(data / f"{name}.jsonl")}
    (out / "merchants.json").write_text(json.dumps(sorted(known)))
    print(f"saved to {out}", flush=True)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("data", type=pathlib.Path)
    what = p.add_mutually_exclusive_group(required=True)
    what.add_argument("--out", type=pathlib.Path, help="train, and save the model here")
    what.add_argument("--score", type=pathlib.Path, help="score this model on the test merchants")
    a = p.parse_args()
    if a.out:
        train(a.data, a.out)
    else:
        test = load(a.data / "test.jsonl")
        report(Classifier.load(a.score.expanduser()), {"test": test, "no category": blank(test)})


if __name__ == "__main__":
    main()
