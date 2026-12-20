"""Small Swift-aware source helpers for MyPlayer's text-only audits.

This is deliberately not a Swift parser or type checker. It only masks comments
and string-literal text while preserving newlines and code inside `\\(...)`
interpolations, which is enough for delimiter and regex-based project audits.
"""

from __future__ import annotations

from bisect import bisect_right
from pathlib import Path
from typing import Iterable


VENDOR_DIR = "KSPlayerCore"


class SwiftLexer:
    def __init__(self, source: str) -> None:
        self.src = source
        self.n = len(source)
        self.out = list(source)
        self.errors: list[tuple[int, str]] = []
        self.line_starts = [0]
        for index, char in enumerate(source):
            if char == "\n":
                self.line_starts.append(index + 1)

    def location(self, index: int) -> tuple[int, int]:
        line_index = bisect_right(self.line_starts, index) - 1
        return line_index + 1, index - self.line_starts[line_index] + 1

    def _error(self, index: int, message: str) -> None:
        self.errors.append((index, message))

    def _blank(self, start: int, end: int) -> None:
        for index in range(max(0, start), min(self.n, end)):
            if self.out[index] not in "\r\n":
                self.out[index] = " "

    def _string_start(self, index: int) -> int | None:
        cursor = index
        hashes = 0
        while cursor < self.n and self.src[cursor] == "#":
            hashes += 1
            cursor += 1
        if cursor < self.n and self.src[cursor] == '"':
            return hashes
        return None

    def _mask_block_comment(self, index: int) -> int:
        start = index
        depth = 0
        cursor = index
        while cursor < self.n:
            if self.src.startswith("/*", cursor):
                depth += 1
                cursor += 2
            elif self.src.startswith("*/", cursor):
                depth -= 1
                cursor += 2
                if depth == 0:
                    self._blank(start, cursor)
                    return cursor
            else:
                cursor += 1
        self._blank(start, self.n)
        self._error(start, "unterminated block comment")
        return self.n

    def _scan_code(self, index: int, stop_at_rparen: bool = False) -> int:
        cursor = index
        paren_depth = 0
        while cursor < self.n:
            if self.src.startswith("//", cursor):
                end = self.src.find("\n", cursor + 2)
                if end < 0:
                    end = self.n
                self._blank(cursor, end)
                cursor = end
                continue
            if self.src.startswith("/*", cursor):
                cursor = self._mask_block_comment(cursor)
                continue

            char = self.src[cursor]
            if char == '"' or char == "#":
                hashes = self._string_start(cursor)
                if hashes is not None:
                    cursor = self._mask_string(cursor, hashes)
                    continue

            if stop_at_rparen:
                if char == "(":
                    paren_depth += 1
                elif char == ")":
                    paren_depth -= 1
                    cursor += 1
                    if paren_depth == 0:
                        return cursor
                    continue
            cursor += 1

        if stop_at_rparen:
            self._error(index, "unterminated string interpolation")
        return self.n

    def _mask_string(self, index: int, hashes: int) -> int:
        start = index
        cursor = index + hashes
        multiline = self.src.startswith('"""', cursor)
        cursor += 3 if multiline else 1
        self._blank(start, cursor)
        closing = ('"""' if multiline else '"') + ("#" * hashes)

        while cursor < self.n:
            if self.src.startswith(closing, cursor):
                self._blank(cursor, cursor + len(closing))
                return cursor + len(closing)

            char = self.src[cursor]
            if not multiline and char in "\r\n":
                self._error(start, "unterminated single-line string literal")
                return cursor

            if char == "\\":
                escape = cursor + 1
                if hashes:
                    seen = 0
                    while escape < self.n and seen < hashes and self.src[escape] == "#":
                        seen += 1
                        escape += 1
                    if seen < hashes:
                        self._blank(cursor, cursor + 1)
                        cursor += 1
                        continue
                if escape < self.n and self.src[escape] == "(":
                    # Keep interpolation code visible to the delimiter audits.
                    self._blank(cursor, escape)
                    cursor = self._scan_code(escape, stop_at_rparen=True)
                    continue
                end = min(self.n, escape + 1)
                self._blank(cursor, end)
                cursor = end
                continue

            self._blank(cursor, cursor + 1)
            cursor += 1

        self._error(start, "unterminated string literal")
        return self.n

    def mask(self) -> str:
        self._scan_code(0)
        return "".join(self.out)


def mask_swift(source: str) -> tuple[str, list[tuple[int, int, str]]]:
    lexer = SwiftLexer(source)
    masked = lexer.mask()
    errors = [
        (lexer.location(index)[0], lexer.location(index)[1], message)
        for index, message in lexer.errors
    ]
    return masked, errors


def read_swift(path: Path) -> str:
    return path.read_text(encoding="utf-8-sig")


def swift_files(root: Path, first_party_only: bool = False) -> list[Path]:
    files = sorted(root.rglob("*.swift"))
    if not first_party_only:
        return files
    return [
        path
        for path in files
        if VENDOR_DIR not in path.relative_to(root).parts
    ]


def matching_brace(masked: str, opening: int) -> int | None:
    if opening < 0 or opening >= len(masked) or masked[opening] != "{":
        return None
    depth = 0
    for index in range(opening, len(masked)):
        char = masked[index]
        if char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                return index
    return None


def collapse_whitespace(text: str) -> str:
    return " ".join(text.split())


def contains_any(haystack: str, needles: Iterable[str]) -> bool:
    return any(needle in haystack for needle in needles)
