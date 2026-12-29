#!/usr/bin/env python3
"""Fine-tune laya on the labeled set from build_eval_set.py, on this machine.

    ~/.laya/venv/bin/python -I scripts/train_laya.py priv/data/eval --time-only
    ~/.laya/venv/bin/python -I scripts/train_laya.py priv/data/eval --out ~/.laya/tuned

Trains on train.jsonl and prints accuracy on dev.jsonl after every epoch, next to
the bar it has to beat: the usual account for each bank category. The best epoch
is saved to --out: the best average of dev, dev without bank categories, and
the held-back merchants in priv/laya/examples.json. Once the settings are settled, score test.jsonl a single time:

    ~/.laya/venv/bin/python -I scripts/train_laya.py priv/data/eval --base ~/.laya/tuned --score-test
"""
import argparse
import json
import pathlib
import random
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import torch
from eval_laya import ACCOUNTS, ASK, E, HEAD_MAX_LEN, MAX_LEN, OPTIONS, score, tidy, usual
from laya import train as lt
from laya.common import collate_items

QUESTION = {"type": "choice", "instructions": ASK, "criteria": {name: "" for name in OPTIONS}}


def load(path):
    return [json.loads(line) for line in path.read_text().splitlines()]


def blank(rows):
    """The same rows from a bank that gives no category, as Schwab and many others do."""
    return [{**r, "state": {**r["state"], "bank_category": ""}} for r in rows if r["state"]["bank_category"]]


def examples(split):
    """Well-known merchants, for accounts one person's history barely covers."""
    path = pathlib.Path(__file__).resolve().parent.parent / "priv/laya/examples.json"
    return [{"state": {"description": e["description"], "bank_category": e["bank_category"]},
             "label": e["account"], "accepted": [e["account"]], "merchant": e["description"]}
            for e in json.loads(path.read_text())[split]]


def items(tok, rows):
    made, skipped = lt.items_from_rows(tok, [
        {"state": tidy(r["state"]), "questions": {"account": QUESTION}, "expected": {"account": r["label"].removeprefix(E)}}
        for r in rows], MAX_LEN, HEAD_MAX_LEN)
    if skipped:
        sys.exit(f"laya could not use some rows: {skipped}")
    return made


def free_memory():
    """MPS keeps freed blocks cached, which starves the next, differently sized batch."""
    if torch.backends.mps.is_available():
        torch.mps.empty_cache()


def predict(model, tok, made, device):
    """[(account, probability)] in row order."""
    out = []
    model.eval()
    with torch.no_grad():
        for start in range(0, len(made), 8):
            chunk = [lt.encode_item(tok, it, MAX_LEN, HEAD_MAX_LEN, None, False) for it in made[start:start + 8]]
            batch = collate_items([chunk], tok.pad_token_id)
            logits = lt._forward(model, batch, device, False, True)
            logits = logits.masked_fill(~batch["marker_mask"].to(device).bool(), -1e9)
            top = logits.softmax(-1).max(-1)
            out += [(ACCOUNTS[i], p) for i, p in zip(top.indices.tolist(), top.values.tolist())]
    free_memory()
    return out


def load_model(base):
    device = lt.resolve_device("auto")
    model, tok, cfg = lt.load_checkpoint(lt.resolve_checkpoint_dir(base))
    return model.to(device), tok, cfg, device


def main():
    p = argparse.ArgumentParser()
    p.add_argument("data", type=pathlib.Path)
    p.add_argument("--base", default="typed-decisions")
    p.add_argument("--epochs", type=int, default=3)
    p.add_argument("--lr", type=float, default=2.5e-5)
    p.add_argument("--micro-batch", type=int, default=4, help="rows held in GPU memory at once")
    p.add_argument("--batch", type=int, default=8, help="rows per weight update")
    p.add_argument("--freeze-encoder", action="store_true")
    p.add_argument("--time-only", action="store_true")
    p.add_argument("--score-test", action="store_true")
    p.add_argument("--out", type=pathlib.Path)
    a = p.parse_args()

    model, tok, cfg, device = load_model(a.base)
    if a.score_test:
        test = load(a.data / "test.jsonl")
        predictions = predict(model, tok, items(tok, test), device)
        print(f"test  bar {score(test, usual(test)):.0%}  model {score(test, predictions):.0%}")
        for cut in (0.5, 0.7, 0.8, 0.9):
            sure = [(r, q) for r, q in zip(test, predictions) if q[1] >= cut]
            print(f"  probability >= {cut}: {len(sure)}/{len(test)} accepted, "
                  f"{sum(q[0] in r['accepted'] for r, q in sure)} right")
        return
    train, dev = load(a.data / "train.jsonl"), load(a.data / "dev.jsonl")
    # Half the rows also appear without a bank category, so the model learns names too.
    train = train + blank(train)[::2] + examples("train")
    checks = {"dev": dev, "no category": blank(dev), "examples": examples("check")}
    train_items, dev_items = items(tok, train), {name: items(tok, rows) for name, rows in checks.items()}

    def accuracies():
        return {name: score(rows, predict(model, tok, dev_items[name], device)) for name, rows in checks.items()}

    def show(result):
        return "  ".join(f"{name} {value:.0%}" for name, value in result.items())

    config = lt.TrainConfig(epochs=a.epochs, micro_batch=a.micro_batch, grad_accum=max(1, a.batch // a.micro_batch), encoder_lr=a.lr, loss="soft-ce",
                            shuffle_options=("choice",), freeze_encoder=a.freeze_encoder, log_every=0)
    longest = max(len(lt.encode_item(tok, i, MAX_LEN, HEAD_MAX_LEN, None, False)["ids"]) for i in train_items[:20]) \
        if a.time_only and "ids" in lt.encode_item(tok, train_items[0], MAX_LEN, HEAD_MAX_LEN, None, False) else "?"
    print(f"{device}, {len(train_items)} train, {len(dev)} dev, tokens {longest}", flush=True)

    if a.time_only:
        sample = random.Random(0).sample(train_items, a.batch * 4)
        lt.train_model(model, tok, sample[:a.batch], lt.TrainConfig(**{**vars(config), "epochs": 1}),
                       device, MAX_LEN, HEAD_MAX_LEN)  # warm up
        started = time.time()
        lt.train_model(model, tok, sample, lt.TrainConfig(**{**vars(config), "epochs": 1}), device, MAX_LEN, HEAD_MAX_LEN)
        step = (time.time() - started) / 4
        steps = -(-len(train_items) // a.batch)
        used = torch.mps.driver_allocated_memory() / 2**30 if device.type == "mps" else 0
        print(f"GPU memory {used:.1f} GB of {torch.mps.recommended_max_memory() / 2**30:.1f} recommended" if used else "")
        print(f"{step:.1f}s per step, {steps} steps per epoch: {step * steps / 60:.1f} min per epoch")
        return

    print(f"bar to beat  dev {score(dev, usual(dev)):.0%}")
    print(f"before       {show(accuracies())}", flush=True)
    started, best = time.time(), 0.0

    def after(epoch, loss):
        nonlocal best
        result = accuracies()
        accuracy = sum(result.values()) / len(result)
        print(f"epoch {epoch + 1:2}     {show(result)}  {(time.time() - started) / 60:.1f} min", flush=True)
        if a.out and accuracy > best:
            out = a.out.expanduser()
            out.mkdir(parents=True, exist_ok=True)
            lt.save_checkpoint(model, tok, {**cfg, "max_len": MAX_LEN, "head_max_len": HEAD_MAX_LEN,
                                            "temperature": [1.0, 1.0, 1.0], "temperature_by_options": {}}, str(out))
            # retrain_laya.py compares this with later data to count new merchants.
            known = {r["merchant"] for n in ("train", "dev", "test") for r in load(a.data / f"{n}.jsonl")}
            (out / "merchants.json").write_text(json.dumps(sorted(known)))
            print(f"             saved to {out}", flush=True)
        best = max(best, accuracy)
        free_memory()
        model.train()

    lt.train_model(model, tok, train_items, config, device, MAX_LEN, HEAD_MAX_LEN, on_epoch_end=after)


if __name__ == "__main__":
    main()
