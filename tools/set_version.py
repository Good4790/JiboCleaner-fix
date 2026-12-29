#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把 Makefile 里的 PACKAGE_VERSION 写进 Info.plist（CI 与本地都可直接用）。"""
import os
import plistlib
import re
import sys
from pathlib import Path


def main() -> None:
    mf = Path("Makefile").read_text(encoding="utf-8")
    m = re.search(r"^PACKAGE_VERSION\s*=\s*(\S+)", mf, re.M)
    if not m:
        sys.exit("Makefile 里没有 PACKAGE_VERSION")
    version = os.environ.get("APP_VERSION") or m.group(1)

    p = Path("JiboCleaner/Info.plist")
    with p.open("rb") as f:
        pl = plistlib.load(f)
    pl["CFBundleShortVersionString"] = version
    pl["CFBundleVersion"] = "1"
    with p.open("wb") as f:
        plistlib.dump(pl, f, sort_keys=False)
    print("Info.plist ->", pl["CFBundleShortVersionString"])


if __name__ == "__main__":
    main()
