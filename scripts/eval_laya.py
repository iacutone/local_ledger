#!/usr/bin/env python3
"""Score a running laya-serve on the labeled set from build_eval_set.py.

    python3 -I scripts/eval_laya.py priv/data/eval --split dev

Asks the same question the app does and compares the answers with the bar a
model has to beat: the usual account for each bank category. Use --split test
only for a final check, never to choose between settings.
"""
import argparse
import collections
import json
import pathlib
import re
import time
import urllib.request

E = "Expenses:"
# Shared with LocalLedger.JevClient, so training and evaluation match the app.
QUESTION = json.loads((pathlib.Path(__file__).resolve().parent.parent / "priv/laya/question.json").read_text())
ASK, ACCOUNTS = QUESTION["instructions"], QUESTION["accounts"]
# laya rereads this list for every merchant, so leaving out "Expenses:" makes each one faster.
OPTIONS = [name.removeprefix(E) for name in ACCOUNTS]
MAX_LEN, HEAD_MAX_LEN = 1024, 896  # keep in step with LocalLedger.JevClient
# Plausible accounts for each bank category, most usual first.
CANDIDATES = {
    "Food & Drink": ["Food:Restaurants", "Food:Coffee", "Food:Delivery", "Food:Alcohol"],
    "Groceries": ["Food:Groceries"],
    "Gas": ["Transportation:Gas"],
    "Travel": ["Travel", "Transportation:Rideshare", "Transportation:Transit", "Transportation"],
    "Entertainment": ["Entertainment", "Entertainment:Streaming"],
    "Shopping": ["Shopping", "Clothing", "Online Services:Amazon", "Online Services:Ebay", "Books", "Pets", "Home"],
    "Health & Wellness": ["Medical", "Personal Care", "Health:Fitness"],
    "Personal": ["Personal Care", "Health:Fitness", "Clothing", "Pets"],
    "Home": ["Home"],
    "Automotive": ["Auto", "Transportation:Gas", "Transportation"],
    "Bills & Utilities": ["Utilities", "Insurance:Car", "Insurance", "Entertainment:Streaming", "Online Services:Google"],
    "Fees & Adjustments": ["Bank Fees"],
    "Gifts & Donations": ["Donations", "Gifts"],
    "Education": ["Education"],
    "Professional Services": ["Professional Services", "Software"],
}


def tidy(state):
    """What the model sees. Keep in step with LocalLedger.JevClient.tidy/1."""
    text = re.sub(r"\s+", " ", re.sub(r"\S*\d\S*", " ", state["description"])).strip()
    return {"description": text or state["description"], "bank_category": state["bank_category"]}


def usual(rows):
    return [(E + CANDIDATES.get(r["state"]["bank_category"], ["Miscellaneous"])[0], 0) for r in rows]


def score(rows, predictions):
    """Accuracy with every merchant counting once, however many spellings it has."""
    merchants = collections.defaultdict(list)
    for row, (account, _) in zip(rows, predictions):
        merchants[row["merchant"]].append(account in row["accepted"])
    return sum(sum(v) / len(v) for v in merchants.values()) / len(merchants)


def body(model, state):
    return {"model": model, "max_len": MAX_LEN, "head_max_len": HEAD_MAX_LEN, "state": tidy(state),
            "questions": {"account": {"type": "choice", "instructions": ASK, "criteria": OPTIONS}}}


def ask(url, model, state):
    request = urllib.request.Request(url + "/v1/systemone", json.dumps(body(model, state)).encode(),
                                     {"content-type": "application/json"})
    answer = json.load(urllib.request.urlopen(request, timeout=30))["answers"]["account"]
    return E + answer["choice"], answer["answer_confidence"]


def main():
    p = argparse.ArgumentParser()
    p.add_argument("data", type=pathlib.Path)
    p.add_argument("--split", default="dev")
    p.add_argument("--model", default="ledger")
    p.add_argument("--url", default="http://localhost:8000")
    a = p.parse_args()
    rows = [json.loads(line) for line in (a.data / f"{a.split}.jsonl").read_text().splitlines()]
    started = time.time()
    predictions = [ask(a.url, a.model, r["state"]) for r in rows]
    took = (time.time() - started) * 1000 / len(rows)
    print(f"{a.split}: bar {score(rows, usual(rows)):.0%}  {a.model} {score(rows, predictions):.0%}  ({took:.0f} ms per row)")


if __name__ == "__main__":
    main()
