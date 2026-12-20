#!/usr/bin/env python3
"""High-signal, text-only compile hazard audit for first-party Swift sources.

Checks:
  1. framework types used without a plausible import;
  2. duplicate top-level type declarations in the app module;
  3. multi-statement `some` returns that forgot an explicit `return`.

It is intentionally conservative and is NOT a Swift type checker. Argument
labels, overload resolution, actor isolation and most missing-symbol errors
still require Xcode/CI compilation.
"""

from __future__ import annotations

import argparse
import re
import sys
from collections import defaultdict
from dataclasses import dataclass
from pathlib import Path

sys.dont_write_bytecode = True

from swift_lex import mask_swift, matching_brace, read_swift, swift_files


IMPORT_RE = re.compile(
    r"(?m)^\s*(?:@testable\s+)?import\s+"
    r"(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?"
    r"(?:[A-Za-z_]\w*\.)*([A-Za-z_]\w*)"
)

FRAMEWORK_RULES: list[tuple[str, re.Pattern[str], set[str]]] = [
    (
        "AVFoundation",
        re.compile(
            r"\b(?:AVPlayer(?:Layer|Item|ViewController)?|AVAssetWriter\w*|"
            r"AVAssetImageGenerator|AVURLAsset|AVAudioSession|"
            r"AVPictureInPictureController|AVLayerVideoGravity|"
            r"AVPlayerTimeControlStatus|AVPlayerItemStatus)\b"
        ),
        {"AVFoundation", "AVKit"},
    ),
    (
        "UIKit",
        re.compile(r"\b(?:UI[A-Z]\w*|UIColor|UIImage)\b"),
        {"UIKit", "SwiftUI"},
    ),
    (
        "Combine",
        re.compile(
            r"(?:@Published\b|\b(?:ObservableObject|AnyCancellable|"
            r"PassthroughSubject|CurrentValueSubject)\b)"
        ),
        {"Combine", "SwiftUI"},
    ),
    (
        "UserNotifications",
        re.compile(r"\bUN[A-Z]\w*\b"),
        {"UserNotifications"},
    ),
    (
        "LocalAuthentication",
        re.compile(r"\b(?:LAContext|LAPolicy|LAError)\b"),
        {"LocalAuthentication"},
    ),
    (
        "MediaPlayer",
        re.compile(r"\bMP[A-Z]\w*\b"),
        {"MediaPlayer", "AVFoundation", "AVKit"},
    ),
    (
        "Photos",
        re.compile(r"\bPH[A-Z]\w*\b"),
        {"Photos", "PhotosUI"},
    ),
    (
        "Network",
        re.compile(r"\bNW[A-Z]\w*\b"),
        {"Network"},
    ),
    (
        "UniformTypeIdentifiers",
        re.compile(r"\bUTType[A-Za-z0-9_]*\b"),
        {"UniformTypeIdentifiers", "SwiftUI", "UIKit"},
    ),
]

TOP_LEVEL_TYPE_RE = re.compile(
    r"^\s*(?P<mods>(?:(?:@[A-Za-z_]\w*(?:\([^)]*\))?|public|internal|"
    r"private|fileprivate|package|open|final|indirect|nonisolated|"
    r"distributed)\s+)*)"
    r"(?P<kind>struct|class|enum|actor|protocol|typealias)\s+"
    r"(?P<name>[A-Za-z_]\w*)"
)

OPAQUE_VAR_RE = re.compile(
    r"\bvar\s+(?P<name>[A-Za-z_]\w*)\s*:\s*some\b[^{};]*\{"
)
OPAQUE_FUNC_RE = re.compile(
    r"\bfunc\s+(?P<name>[A-Za-z_]\w*)\s*(?:<[^>{}\n]*>)?\s*"
    r"\([^{};]*?\)\s*(?:async\s+)?(?:throws(?:\([^)]*\))?\s*)?"
    r"->\s*some\b[^{};]*\{",
    re.DOTALL,
)


@dataclass(frozen=True)
class TypeDeclaration:
    path: Path
    line: int
    kind: str
    name: str
    is_private: bool


def line_of(text: str, index: int) -> int:
    return text.count("\n", 0, index) + 1


def audit_imports(path: Path, masked: str) -> list[str]:
    imported = set(IMPORT_RE.findall(masked))
    problems: list[str] = []
    for module, pattern, accepted in FRAMEWORK_RULES:
        match = pattern.search(masked)
        if match is None or imported & accepted:
            continue
        line = line_of(masked, match.start())
        problems.append(
            f"{path}:{line}: 使用 {match.group(0)}（{module}）但未 import "
            f"{' / '.join(sorted(accepted))}"
        )
    return problems


def top_level_types(path: Path, masked: str) -> list[TypeDeclaration]:
    declarations: list[TypeDeclaration] = []
    depth = 0
    for line_number, line in enumerate(masked.splitlines(), start=1):
        if depth == 0:
            match = TOP_LEVEL_TYPE_RE.match(line)
            if match:
                modifiers = match.group("mods")
                declarations.append(
                    TypeDeclaration(
                        path=path,
                        line=line_number,
                        kind=match.group("kind"),
                        name=match.group("name"),
                        is_private=bool(
                            re.search(r"\b(?:private|fileprivate)\b", modifiers)
                        ),
                    )
                )
        depth += line.count("{") - line.count("}")
    return declarations


def audit_duplicate_types(
    declarations_by_file: dict[Path, list[TypeDeclaration]],
) -> list[str]:
    by_name: dict[str, list[TypeDeclaration]] = defaultdict(list)
    for declarations in declarations_by_file.values():
        for declaration in declarations:
            by_name[declaration.name].append(declaration)

    problems: list[str] = []
    for name, declarations in sorted(by_name.items()):
        if len(declarations) < 2:
            continue
        paths = {declaration.path for declaration in declarations}
        if len(paths) > 1 and any(d.is_private for d in declarations):
            # A file-scoped private declaration may legally shadow a name used
            # in another file. Same-file duplicates are still handled below.
            public_like = [d for d in declarations if not d.is_private]
            if len(public_like) <= 1:
                continue
        if len(paths) == 1 and not all(d.is_private for d in declarations):
            # Same-file private/internal redeclaration is still invalid.
            pass
        where = ", ".join(
            f"{d.path.name}:{d.line} {d.kind}" for d in declarations
        )
        problems.append(f"顶层类型 {name} 重复声明：{where}")
    return problems


def top_level_code(body: str) -> str:
    """Blank nested brace bodies while preserving top-level tokens."""
    result = list(body)
    depth = 0
    for index, char in enumerate(body):
        if char == "{":
            depth += 1
            result[index] = " "
        elif char == "}":
            depth = max(0, depth - 1)
            result[index] = " "
        elif depth > 0 and char not in "\r\n":
            result[index] = " "
    return "".join(result)


def standalone_value_declaration(top_level: str) -> re.Match[str] | None:
    for match in re.finditer(r"\b(?:let|var)\b", top_level):
        prefix = top_level[max(0, match.start() - 80):match.start()]
        # `if let`, `guard let`, `while let`, `case let`, `for ... in` are
        # conditions/patterns, not standalone declarations in the body.
        words = re.findall(r"[A-Za-z_]\w*", prefix)
        if words and words[-1] in {
            "if", "guard", "while", "case", "for", "catch", "in",
        }:
            continue
        if re.search(r"\b(?:if|guard|while)\b[^;{}\n]*,\s*$", prefix):
            continue
        return match
    return None


def audit_opaque_returns(path: Path, masked: str) -> list[str]:
    problems: list[str] = []
    matches: list[re.Match[str]] = []
    matches.extend(OPAQUE_VAR_RE.finditer(masked))
    matches.extend(OPAQUE_FUNC_RE.finditer(masked))
    matches.sort(key=lambda item: item.start())
    for match in matches:
        # SwiftUI's View.body requirement is implicitly @ViewBuilder; local
        # bindings such as `let _ = revision` are valid there without `return`.
        if match.re is OPAQUE_VAR_RE and match.group("name") == "body":
            continue
        opening = match.end() - 1
        closing = matching_brace(masked, opening)
        if closing is None:
            continue
        prefix = masked[max(0, match.start() - 320):match.start()]
        if re.search(r"@ViewBuilder\b[^;{}]*$", prefix):
            continue
        body = masked[opening + 1:closing]
        top_level = top_level_code(body)
        if re.search(r"\breturn\b", top_level):
            continue
        reason = ""
        declaration = standalone_value_declaration(top_level)
        if declaration:
            reason = f"顶层 {declaration.group(0)} 声明"
        else:
            control = re.search(
                r"(?m)^\s*(guard|for|while|repeat|defer)\b", top_level
            )
            if control:
                reason = f"顶层 {control.group(0)} 语句"
        if not reason:
            continue
        problems.append(
            f"{path}:{line_of(masked, match.start())}: "
            f"`{match.group('name')}` 返回 some 且含{reason}，"
            "多语句函数/属性需显式 return（@ViewBuilder 除外）"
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
        print(f"[FAIL] audit_compile: Swift 根目录不存在：{root}")
        return 2

    files = swift_files(root, first_party_only=True)
    problems: list[str] = []
    declarations_by_file: dict[Path, list[TypeDeclaration]] = {}
    for path in files:
        source = read_swift(path)
        masked, lexical_errors = mask_swift(source)
        if lexical_errors:
            # braces.py owns lexical diagnostics; avoid cascading noise here.
            problems.extend(
                f"{path}:{line}:{column}: 词法未闭合，先运行 braces.py（{message}）"
                for line, column, message in lexical_errors
            )
            continue
        problems.extend(audit_imports(path, masked))
        declarations_by_file[path] = top_level_types(path, masked)
        problems.extend(audit_opaque_returns(path, masked))
    problems.extend(audit_duplicate_types(declarations_by_file))

    if problems:
        print(f"[FAIL] audit_compile: {len(problems)} 个高置信编译风险")
        for problem in problems[:80]:
            print("  " + problem)
        if len(problems) > 80:
            print(f"  … 另有 {len(problems) - 80} 项")
        return 1
    type_count = sum(len(items) for items in declarations_by_file.values())
    print(
        f"[PASS] audit_compile: {len(files)} 个自研 Swift 文件，"
        f"{type_count} 个顶层类型；import/重复定义/多语句 some return 未发现问题"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
