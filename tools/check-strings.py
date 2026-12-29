#!/usr/bin/env python3
"""Fails if a text in the string catalog has no German translation (used in CI).

English is the source language: the keys are the English texts, German is a translation.
"""
import json
import pathlib
import sys

path = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "App/Resources/Localizable.xcstrings")
catalog = json.loads(path.read_text())
missing = [key for key, entry in catalog["strings"].items()
           if entry.get("shouldTranslate") is not False
           and not entry.get("localizations", {}).get("de", {}).get("stringUnit", {}).get("value")]
for key in missing:
    print(f"missing German: {key!r}")
sys.exit(1 if missing else 0)
