#!/usr/bin/env python3
"""Run all four MyPlayer source audits and return a combined exit status."""

from __future__ import annotations

import os
import subprocess
import sys
from pathlib import Path


SCRIPTS = [
    "braces.py",
    "audit_compile.py",
    "audit_access.py",
    "audit_gesture_fix.py",
]


def main() -> int:
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")
    here = Path(__file__).resolve().parent
    env = os.environ.copy()
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    failed: list[str] = []
    for name in SCRIPTS:
        print(f"\n== {name} ==", flush=True)
        result = subprocess.run(
            [sys.executable, "-B", str(here / name)],
            env=env,
        )
        if result.returncode != 0:
            failed.append(name)
    print("\n== 汇总 ==")
    if failed:
        print("未通过：" + "、".join(failed))
        return 1
    print("四项源码审计全部通过；仍不等于 Xcode 编译或真机验证。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
