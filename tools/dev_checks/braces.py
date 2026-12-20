#!/usr/bin/env python3
"""Check Swift delimiter and comment/string closure.

This is a lexical scan, not a Swift parser. It understands line/nested block
comments, ordinary/raw/multiline strings, and code inside string interpolation.
"""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

sys.dont_write_bytecode = True

from swift_lex import mask_swift, read_swift, swift_files


PAIRS = {"(": ")", "[": "]", "{": "}"}
CLOSERS = {value: key for key, value in PAIRS.items()}


def line_column(text: str, index: int) -> tuple[int, int]:
    line = text.count("\n", 0, index) + 1
    last_newline = text.rfind("\n", 0, index)
    return line, index - last_newline


def check_file(path: Path) -> list[str]:
    source = read_swift(path)
    masked, lexical_errors = mask_swift(source)
    problems = [
        f"{path}:{line}:{column}: {message}"
        for line, column, message in lexical_errors
    ]
    stack: list[tuple[str, int]] = []
    for index, char in enumerate(masked):
        if char in PAIRS:
            stack.append((char, index))
        elif char in CLOSERS:
            if not stack:
                line, column = line_column(source, index)
                problems.append(
                    f"{path}:{line}:{column}: unexpected closing '{char}'"
                )
                continue
            opener, opening_index = stack.pop()
            if opener != CLOSERS[char]:
                line, column = line_column(source, index)
                open_line, open_column = line_column(source, opening_index)
                problems.append(
                    f"{path}:{line}:{column}: '{char}' closes '{opener}' "
                    f"opened at {open_line}:{open_column}"
                )
    for opener, opening_index in stack:
        line, column = line_column(source, opening_index)
        problems.append(
            f"{path}:{line}:{column}: unclosed '{opener}', expected '{PAIRS[opener]}'"
        )
    return problems


def main() -> int:
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")
    default_root = Path(__file__).resolve().parents[2] / "MyPlayer"
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=default_root)
    args = parser.parse_args()
    root = args.root.resolve()
    if not root.is_dir():
        print(f"[FAIL] braces: Swift 根目录不存在：{root}")
        return 2

    files = swift_files(root)
    problems: list[str] = []
    for path in files:
        problems.extend(check_file(path))
    if problems:
        print(f"[FAIL] braces: {len(problems)} 个词法/括号问题")
        for problem in problems[:80]:
            print("  " + problem)
        if len(problems) > 80:
            print(f"  … 另有 {len(problems) - 80} 项")
        return 1
    print(f"[PASS] braces: {len(files)} 个 Swift 文件，括号与字符串/注释闭合")
    return 0


if __name__ == "__main__":
    sys.exit(main())
