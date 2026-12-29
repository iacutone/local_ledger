#!/usr/bin/env python3
"""Score a running serve_classifier.py on the labeled set from build_eval_set.py.

    python3 -I scripts/eval_classifier.py priv/data/eval --split dev

Compares the answers with the bar a model has to beat: the usual account for
each bank category. Use --split test only for a final check, never to choose
between settings.
"""
import argparse
import collections
import json
import pathlib
import time
import urllib.request

E = "Expenses:"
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


def usual(rows):
    return [(E + CANDIDATES.get(r["state"]["bank_category"], ["Miscellaneous"])[0], 0) for r in rows]


def score(rows, predictions):
    """Accuracy with every merchant counting once, however many spellings it has."""
    merchants = collections.defaultdict(list)
    for row, (account, _) in zip(rows, predictions):
        merchants[row["merchant"]].append(account in row["accepted"])
    return sum(sum(v) / len(v) for v in merchants.values()) / len(merchants)


def blank(rows):
    """The same rows from a bank that gives no category, as Schwab and many others do."""
    return [{**r, "state": {**r["state"], "bank_category": ""}} for r in rows]


def ask(url, state):
    body = json.dumps({key: state[key] for key in ("description", "bank_category")}).encode()
    request = urllib.request.Request(url + "/classify", body, {"content-type": "application/json"})
    answer = json.load(urllib.request.urlopen(request, timeout=30))
    return answer["account"], answer["confidence"]


def main():
    p = argparse.ArgumentParser()
    p.add_argument("data", type=pathlib.Path)
    p.add_argument("--split", default="dev")
    p.add_argument("--url", default="http://localhost:8001")
    a = p.parse_args()
    rows = [json.loads(line) for line in (a.data / f"{a.split}.jsonl").read_text().splitlines()]
    for name, rows in ((a.split, rows), (f"{a.split}, no category", blank(rows))):
        started = time.time()
        predictions = [ask(a.url, r["state"]) for r in rows]
        took = (time.time() - started) * 1000 / len(rows)
        print(f"{name}: bar {score(rows, usual(rows)):.0%}  model {score(rows, predictions):.0%}  ({took:.0f} ms per row)")


if __name__ == "__main__":
    main()
