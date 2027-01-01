#!/usr/bin/env python3
"""Checks docs/store/listing.md against App Store Connect's character limits."""
import pathlib
import re
import sys

text = (pathlib.Path(__file__).resolve().parent.parent / "docs/store/listing.md").read_text(encoding="utf-8")
failed = False
for language in re.split(r"^## ", text, flags=re.M)[1:]:
    title = language.splitlines()[0]
    for field, limit, body in re.findall(r"^### (.+?) \((\d+)\)\n(.*?)(?=^### |\Z)", language, flags=re.M | re.S):
        if not limit.isdigit() or "What" in field:
            continue
        count = len(body.strip())
        ok = count <= int(limit)
        failed |= not ok
        print(f"{'ok  ' if ok else 'LONG'} {title:<28} {field:<18} {count}/{limit}")
sys.exit(failed)
