#!/usr/bin/env python3
"""Turn categorized ledger files into a labeled set for evaluating laya.

    python3 -I scripts/build_eval_set.py ~/ledger priv/data/eval

Writes train/dev/test.jsonl from entries a person labeled: 2019-2021, and any marked
"Checked: yes" by the app. The rest may be the model's own guesses and go to later.jsonl. Every spelling of a merchant
lands in one split, so dev and test only measure merchants training never saw.
The output is real financial data: keep it out of git.
"""
import collections
import hashlib
import html
import json
import pathlib
import re
import sys

E = "Expenses:"
# Old account -> acceptable accounts in JevClient's list. None: no equivalent.
ACCOUNTS = {
    "Food:Restaurants": ["Food:Restaurants"], "Food:Bar": ["Food:Restaurants"],
    "Food:Takeout": ["Food:Restaurants", "Food:Delivery"],
    "Food:Delivery": ["Food:Delivery"], "Food:Coffee": ["Food:Coffee"], "Coffee": ["Food:Coffee"],
    "Food:Groceries": ["Food:Groceries"], "Food:Groceries:Publix": ["Food:Groceries"],
    "Food:Groceries:Costco": ["Food:Groceries"], "Groceries": ["Food:Groceries"],
    "Liquor Store": ["Food:Alcohol"],
    "Online Services:Amazon": ["Online Services:Amazon"],
    "Online Services:Aamazon": ["Online Services:Amazon"],
    "Online Services:Hulu": ["Entertainment:Streaming"], "Online Services:Ebay": ["Online Services:Ebay"],
    "Ebay": ["Online Services:Ebay"], "Online Services:Apple": ["Online Services:Apple"],
    "Online Services:Name Cheap": ["Online Services:TLD"], "Online Services:TLD": ["Online Services:TLD"],
    "Online Services:Music": ["Entertainment:Streaming", "Online Services:Google"],
    "Online Services:Google Music": ["Entertainment:Streaming", "Online Services:Google"],
    "Online Services:Spotify": ["Entertainment:Streaming"], "Online Services:HBO": ["Entertainment:Streaming"],
    "Online Services:Etsy": ["Shopping"], "Online Services:Zappos": ["Clothing"],
    "Entertainment": ["Entertainment"], "Entertainment:Movies": ["Entertainment"],
    "Software:Games": ["Entertainment"],
    "Shopping": ["Shopping"], "Shopping:Target": ["Shopping"], "Shopping:Zappos": ["Clothing"],
    "Shopping:Marshalls": ["Clothing", "Shopping"], "Shopping:Macys": ["Clothing", "Shopping"],
    "Shopping:Walgreens": ["Medical", "Shopping"], "Shopping:Barnes and Noble": ["Books"],
    "Clothing": ["Clothing"], "Clothes": ["Clothing"], "Clothing:Marshalls": ["Clothing", "Shopping"],
    "Clothing:Macys": ["Clothing", "Shopping"], "Clothing:Ross": ["Clothing", "Shopping"],
    "Macys:Clothing": ["Clothing", "Shopping"], "Books": ["Books"],
    "Medical": ["Medical"], "Health and Beauty": ["Personal Care"], "Health:Massage": ["Personal Care"],
    "Personal Care": ["Personal Care"], "Gym": ["Health:Fitness"], "Fitness": ["Health:Fitness"],
    "Health:Fitness": ["Health:Fitness"], "Pets": ["Pets"], "Furniture": ["Home"], "Home": ["Home"],
    "Gardening": ["Home"], "Phone": ["Utilities"], "Internet": ["Utilities"],
    "Phone and Internet": ["Utilities"], "Utilities": ["Utilities"],
    "Gas": ["Transportation:Gas"], "Fuel": ["Transportation:Gas"],
    "Transportation:Gas": ["Transportation:Gas"], "Car": ["Transportation:Gas"], "Auto": ["Auto"],
    "Travel:Taxi": ["Transportation:Rideshare"], "Transportation:Rideshare": ["Transportation:Rideshare"],
    "Travel:Bus": ["Transportation:Transit"], "Travel:Train": ["Transportation:Transit"],
    "Travel:Toll": ["Transportation"], "Transportation:Toll": ["Transportation"],
    "Travel:Parking": ["Transportation"], "Car:Parking": ["Transportation"],
    "Travel": ["Travel"], "Travel:Flights": ["Travel"], "Travel:Hotel": ["Travel"],
    "Travel:Hotels": ["Travel"], "Travel:Car": ["Travel"], "Travel:Cars": ["Travel"],
    "Insurance:Auto": ["Insurance:Car"], "Auto Insurance": ["Insurance:Car"],
    "Insurance:Car": ["Insurance:Car"], "Insurance:Renter": ["Insurance"], "Insurance": ["Insurance"],
    "Postage": ["Postage"], "Government Fees": ["Government Fees"], "Govt": ["Government Fees"],
    "Credit Card Fee": ["Bank Fees"], "Tax Service": ["Professional Services", "Taxes"],
    "Fees:Membership": ["Bank Fees", "Miscellaneous"],
    "Education": ["Education"], "Tuition & Fees": ["Education"], "Laundry": ["Laundry"],
    "Software": ["Software"], "Software:Education": ["Software", "Education"],
    "Professional Services": ["Professional Services"], "Gift": ["Gifts"], "Gifts": ["Gifts"],
    "Gifts & Donations": ["Donations", "Gifts"], "Donations": ["Donations"],
    "Bike": ["Transportation", "Shopping"], "Travel:Bicycle": ["Transportation"],
    "Cleaner": ["Laundry", "Home"], "Office Supplies": ["Shopping"], "Travel:UHaul": ["Travel"],
}
HAND_LABELED = {"2019", "2020", "2021"}
# The app writes both dates as YYYY-MM-DD; older entries have MM/DD/YYYY second.
HEADER = re.compile(r"^\d{4}-\d\d-\d\d\s+(?:\d\d/\d\d/\d{4}|\d{4}-\d\d-\d\d);\s*(.*)$")
CHECKED = re.compile(r"^\s+;\s*Checked:\s*yes\s*$", re.M)
LISTED = {name.removeprefix(E) for name in json.loads(
    (pathlib.Path(__file__).resolve().parent.parent / "priv/laya/question.json").read_text())["accounts"]}
PREFIX = re.compile(r"^(SQ|TST|PAYPAL|PY|SP|IN|CKE|FSP|EB|BT)\s*\*\s*")


def merchant_key(description):
    """First real word, so 'STARBUCKS 123' and 'STARBUCKS STORE 9' stay together."""
    words = re.findall(r"[A-Z&']{2,}", PREFIX.sub("", description.upper()))
    return next((w for w in words if w not in {"THE", "OF", "LA", "EL"}), description.upper())


def entries(path):
    for block in re.split(r"\n\s*\n", path.read_text(encoding="utf-8", errors="replace")):
        lines = [line for line in block.splitlines() if line.strip()]
        match = HEADER.match(lines[0]) if lines else None
        if not match:
            continue
        parts = [p.strip() for p in html.unescape(match[1]).split(";") if p.strip()]
        account = next((re.split(r"\t|  ", line.strip())[0] for line in lines[1:]
                        if re.match(r"\s+Expenn?ses:", line)), None)
        amount = re.search(r"(-?)\$\s*(-?)([\d.,]+)", "\n".join(lines[1:]))
        if account is None or amount is None or not parts:
            continue
        # Description; Category; Type, where Category may be missing.
        yield {
            "description": parts[0],
            "bank_category": parts[1] if len(parts) > 2 else "",
            "amount": ("-" if amount[1] or amount[2] else "") + amount[3].replace(",", ""),
        }, re.sub(r"^Expenn?ses:", "", account), bool(CHECKED.search(block))


def main(source, out):
    out.mkdir(parents=True, exist_ok=True)
    unique, skipped, total = {}, collections.Counter(), 0
    paths = [p for pattern in ("credit-card*.ledger", "checking*.ledger") for p in source.rglob(pattern)]
    for path in sorted(paths):
        for state, account, checked in entries(path):
            total += 1
            accepted = ACCOUNTS.get(account) or ([account] if account in LISTED else None)
            if accepted is None:
                skipped[account] += 1
                continue
            group = "hand" if checked or path.parent.name in HAND_LABELED else "later"
            text = re.sub(r"\s+", " ", re.sub(r"\S*\d\S*", lambda m: m[0].split("*")[0] if "*" in m[0] else "", state["description"].upper())).strip()
            row = unique.setdefault((group, text), {"state": state, "votes": collections.Counter(), "count": 0})
            row["count"] += 1
            row["votes"][account] += 1

    splits = collections.defaultdict(list)
    for (group, _), row in unique.items():
        key = merchant_key(row["state"]["description"])
        accepted = sorted({E + a for old in row["votes"] for a in ACCOUNTS.get(old, [old])})
        usual = row["votes"].most_common(1)[0][0]
        label = E + ACCOUNTS.get(usual, [usual])[0]
        bucket = int(hashlib.sha256(key.encode()).hexdigest(), 16) % 10
        name = "later" if group == "later" else "test" if bucket < 2 else "dev" if bucket < 4 else "train"
        splits[name].append({"state": row["state"], "label": label, "accepted": accepted,
                             "count": row["count"], "merchant": key})
    for name, rows in splits.items():
        with open(out / (name + ".jsonl"), "w", encoding="utf-8") as fh:
            fh.writelines(json.dumps(r) + "\n" for r in rows)
        print(f"{name:6} {len(rows):5} distinct descriptions, {sum(r['count'] for r in rows):5} transactions")
    print(f"{total} expense entries; skipped {sum(skipped.values())}: {dict(skipped.most_common())}")


if __name__ == "__main__":
    main(pathlib.Path(sys.argv[1]).expanduser(), pathlib.Path(sys.argv[2]))
