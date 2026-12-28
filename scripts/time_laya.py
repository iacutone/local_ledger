#!/usr/bin/env python3
"""Print one request like the app's, for deploy_laya.sh to time on the server."""
import json
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from eval_laya import body

print(json.dumps(body("ledger", {"description": "TRADER JOE'S", "bank_category": "Groceries"})))
