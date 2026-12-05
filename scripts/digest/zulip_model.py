#!/usr/bin/env python3
"""Derive the model-input subset from a stored Zulip raw snapshot and report
whether the snapshot has any summary-mode content.

Network-free and token-free. It only reads a local snapshot and reuses
zulip_lib.select_model_input (the same subset zulip_fetch wrote at capture time),
so a day whose AI summary failed can be retried from its durable snapshot on a
later login, and the pull can tell up front whether booting the sandbox is even
needed. Prints "1" when the snapshot has summary-mode content, else "0".

Run isolated (the snapshot is untrusted data):
    python3 -I zulip_model.py --raw RAW.json [--out MODEL.json]
"""
from __future__ import annotations

import argparse
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import zulip_lib as zl  # noqa: E402


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description="Derive Zulip model-input from a raw snapshot.")
    parser.add_argument("--raw", required=True)
    parser.add_argument("--out", help="write the model-input subset here (optional)")
    args = parser.parse_args(argv)

    with open(args.raw, encoding="utf-8") as handle:
        snapshot = json.load(handle)
    if args.out:
        with open(args.out, "w", encoding="utf-8") as handle:
            json.dump(zl.select_model_input(snapshot), handle, indent=2, ensure_ascii=False)
    print("1" if zl.has_summary_content(snapshot) else "0")
    return 0


if __name__ == "__main__":
    sys.exit(main())
