#!/usr/bin/env python3
"""Conservative cross-file access audit for first-party Swift sources.

Catches:
  * cross-file use of top-level private/fileprivate types and functions;
  * qualified access to private/fileprivate stored properties/constants
    (`Owner.member` or `Owner.shared.member`).

Instance members reached through arbitrary variables need real type
resolution and are intentionally left to the Swift compiler.
"""

from __future__ import annotations

import argparse
import re
import sys
from dataclasses import dataclass
from pathlib import Path

sys.dont_write_bytecode = True

from swift_lex import mask_swift, matching_brace, read_swift, swift_files


TOP_LEVEL_TYPE_RE = re.compile(
    r"^\s*(?P<mods>(?:(?:@[A-Za-z_]\w*(?:\([^)]*\))?|public|internal|"
    r"private|fileprivate|package|open|final|indirect|nonisolated|"
    r"distributed)\s+)*)"
    r"(?:struct|class|enum|actor|protocol|typealias)\s+([A-Za-z_]\w*)"
)
TOP_LEVEL_FUNC_RE = re.compile(
    r"^\s*(?P<mods>(?:(?:@[A-Za-z_]\w*(?:\([^)]*\))?|"
    r"private|fileprivate|nonisolated)\s+)*)"
    r"func\s+([A-Za-z_]\w*)"
)
TYPE_RANGE_RE = re.compile(
    r"\b(struct|class|enum|actor|protocol|extension)\s+([A-Za-z_]\w*)"
    r"[^{};]*\{"
)
MEMBER_DECL_RE = re.compile(
    r"\b(?:private|fileprivate)\b(?!\s*\(\s*set\s*\))"
    r"(?:\s+(?:static|class|override|final|mutating|nonisolated|lazy|weak|"
    r"unowned|dynamic|required|convenience|@[A-Za-z_]\w*(?:\([^)]*\))?))*"
    r"\s+(func|var|let)\s+([A-Za-z_]\w*)"
)


@dataclass(frozen=True)
class TypeRange:
    name: str
    opening: int
    closing: int

    @property
    def span(self) -> int:
        return self.closing - self.opening


@dataclass(frozen=True)
class PrivateMember:
    owner: str
    name: str
    kind: str
    path: Path
    line: int


def line_of(text: str, index: int) -> int:
    return text.count("\n", 0, index) + 1


def top_level_private_declarations(path: Path, masked: str) -> tuple[list[str], list[str]]:
    private_types: list[str] = []
    private_funcs: list[str] = []
    depth = 0
    for line in masked.splitlines():
        if depth == 0:
            type_match = TOP_LEVEL_TYPE_RE.match(line)
            if type_match and re.search(
                r"\b(?:private|fileprivate)\b", type_match.group("mods")
            ):
                private_types.append(type_match.group(2))
            func_match = TOP_LEVEL_FUNC_RE.match(line)
            if func_match and re.search(
                r"\b(?:private|fileprivate)\b", func_match.group("mods")
            ):
                private_funcs.append(func_match.group(2))
        depth += line.count("{") - line.count("}")
    return private_types, private_funcs


def type_ranges(masked: str) -> list[TypeRange]:
    ranges: list[TypeRange] = []
    for match in TYPE_RANGE_RE.finditer(masked):
        kind, name = match.group(1), match.group(2)
        if kind == "class" and name in {"func", "var", "let", "subscript", "init"}:
            continue
        opening = match.end() - 1
        closing = matching_brace(masked, opening)
        if closing is not None:
            ranges.append(TypeRange(name=name, opening=opening, closing=closing))
    return ranges


def private_members(path: Path, masked: str) -> list[PrivateMember]:
    ranges = type_ranges(masked)
    members: list[PrivateMember] = []
    for match in MEMBER_DECL_RE.finditer(masked):
        # A private overload may coexist with an accessible overload of the
        # same function name; a text scan cannot resolve that call.
        if match.group(1) == "func":
            continue
        position = match.start()
        owners = [
            item for item in ranges
            if item.opening < position < item.closing
        ]
        if not owners:
            continue  # Top-level declarations are handled separately.
        owner = min(owners, key=lambda item: item.span)
        members.append(
            PrivateMember(
                owner=owner.name,
                name=match.group(2),
                kind=match.group(1),
                path=path,
                line=line_of(masked, position),
            )
        )
    return members


def main() -> int:
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")
    default_root = Path(__file__).resolve().parents[2] / "MyPlayer"
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=default_root)
    args = parser.parse_args()
    root = args.root.resolve()
    if not root.is_dir():
        print(f"[FAIL] audit_access: Swift 根目录不存在：{root}")
        return 2

    files = swift_files(root, first_party_only=True)
    masked_by_file: dict[Path, str] = {}
    private_types: dict[str, set[Path]] = {}
    private_funcs: dict[str, set[Path]] = {}
    private_method_names: dict[Path, set[str]] = {}
    members: list[PrivateMember] = []
    for path in files:
        source = read_swift(path)
        masked, lexical_errors = mask_swift(source)
        if lexical_errors:
            print(f"[FAIL] audit_access: {path} 词法未闭合，先运行 braces.py")
            return 1
        masked_by_file[path] = masked
        types, funcs = top_level_private_declarations(path, masked)
        for name in types:
            private_types.setdefault(name, set()).add(path)
        for name in funcs:
            private_funcs.setdefault(name, set()).add(path)
        private_method_names[path] = {
            match.group(2)
            for match in MEMBER_DECL_RE.finditer(masked)
            if match.group(1) == "func"
        }
        members.extend(private_members(path, masked))

    problems: list[str] = []
    for path, masked in masked_by_file.items():
        for name, declared_in in private_types.items():
            if path in declared_in:
                continue
            match = re.search(rf"\b{re.escape(name)}\b", masked)
            if match:
                problems.append(
                    f"{path}:{line_of(masked, match.start())}: "
                    f"跨文件使用 {sorted(declared_in)[0].name} 的 private/fileprivate 类型 {name}"
                )
        for name, declared_in in private_funcs.items():
            if path in declared_in or name in private_method_names.get(path, set()):
                continue
            match = re.search(rf"(?<![.\w]){re.escape(name)}\s*\(", masked)
            if match:
                problems.append(
                    f"{path}:{line_of(masked, match.start())}: "
                    f"跨文件调用 {sorted(declared_in)[0].name} 的 private/fileprivate 函数 {name}"
                )

    for member in members:
        direct = re.compile(
            rf"\b{re.escape(member.owner)}\s*\.\s*{re.escape(member.name)}\b"
        )
        via_shared = re.compile(
            rf"\b{re.escape(member.owner)}\s*\.\s*shared\s*\.\s*"
            rf"{re.escape(member.name)}\b"
        )
        for path, masked in masked_by_file.items():
            if path == member.path:
                continue
            match = direct.search(masked) or via_shared.search(masked)
            if match:
                problems.append(
                    f"{path}:{line_of(masked, match.start())}: "
                    f"跨文件访问 {member.owner}.{member.name}，但它在 "
                    f"{member.path.name}:{member.line} 声明为 private/fileprivate"
                )

    if problems:
        print(f"[FAIL] audit_access: {len(problems)} 个疑似跨文件私有访问")
        for problem in problems[:80]:
            print("  " + problem)
        if len(problems) > 80:
            print(f"  … 另有 {len(problems) - 80} 项")
        return 1
    print(
        f"[PASS] audit_access: {len(files)} 个自研 Swift 文件，"
        f"{len(private_types)} 个顶层私有类型、{len(private_funcs)} 个顶层私有函数、"
        f"{len(members)} 个私有成员声明；未发现可静态确认的跨文件越权访问"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
